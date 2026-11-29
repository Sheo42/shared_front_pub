"""The shared front's sites (README.md): reads the sites folder, refuses what it cannot
serve safely, and prints what edge.sh needs.

A site is two files in the sites folder, with the same name (lower-case letters, digits and "-", a letter first):

- `<site>.caddy`: the site's Caddy blocks (its names, its TLS authority, its headers, where it proxies to);
- `<site>.net`: its own Docker network, which only Caddy and that site's service share:

      SUBNET=172.31.250.0/29        a private IPv4 subnet, no other site's
      GATEWAY=172.31.250.1          in SUBNET; a project on another Docker engine publishes its port here
      CADDY_IP=172.31.250.2         Caddy's fixed address on it: the one proxy the site's service believes
      DYNAMIC_RANGE=172.31.250.4/30 where Docker gives other addresses; must not hold GATEWAY nor CADDY_IP

Any other file in the folder is refused: the folder is mounted into Caddy whole, and nothing else of a project must
reach the container.

Usage (by edge.sh):
  python3 sites.py networks <sites-dir> <project>   one line per site: <network> <subnet> <gateway> <range>
  python3 sites.py compose <sites-dir> <project>    the compose file that puts Caddy on each site's network
"""

from __future__ import annotations

import ipaddress
import json
import re
import sys
from dataclasses import dataclass
from pathlib import Path

SITE = re.compile(r"^[a-z][a-z0-9-]{0,30}$")
PROJECT = re.compile(r"^[a-z0-9][a-z0-9_-]{0,40}$")
KEYS = ("SUBNET", "GATEWAY", "CADDY_IP", "DYNAMIC_RANGE")
LINE = re.compile(r"^([A-Z_]+)=(\S+)$")


class SiteError(Exception):
    pass


@dataclass(frozen=True)
class Site:
    name: str
    subnet: ipaddress.IPv4Network
    gateway: ipaddress.IPv4Address
    caddy_ip: ipaddress.IPv4Address
    dynamic: ipaddress.IPv4Network

    def network(self, project: str) -> str:
        return f"{project}-{self.name}"


def read_net(path: Path) -> Site:
    values: dict[str, str] = {}
    for n, raw in enumerate(path.read_text(encoding="utf-8").splitlines(), 1):
        line = raw.strip()
        if not line or line.startswith("#"):
            continue
        m = LINE.match(line)
        if not m or m.group(1) not in KEYS:
            raise SiteError(f"{path.name} line {n}: expected one of {', '.join(KEYS)} as NAME=value, not {raw!r}")
        if m.group(1) in values:
            raise SiteError(f"{path.name}: {m.group(1)} given twice")
        values[m.group(1)] = m.group(2)
    missing = [k for k in KEYS if k not in values]
    if missing:
        raise SiteError(f"{path.name}: {', '.join(missing)} missing")
    try:
        subnet = ipaddress.IPv4Network(values["SUBNET"], strict=True)
        gateway = ipaddress.IPv4Address(values["GATEWAY"])
        caddy = ipaddress.IPv4Address(values["CADDY_IP"])
        dynamic = ipaddress.IPv4Network(values["DYNAMIC_RANGE"], strict=True)
    except ValueError as e:
        raise SiteError(f"{path.name}: {e}") from None
    name = path.stem
    if not subnet.is_private:
        raise SiteError(f"{path.name}: SUBNET {subnet} is not a private range")
    if subnet.num_addresses < 8:
        raise SiteError(f"{path.name}: SUBNET {subnet} is smaller than a /29")
    hosts = set(subnet.hosts())
    for key, ip in (("GATEWAY", gateway), ("CADDY_IP", caddy)):
        if ip not in hosts:
            raise SiteError(f"{path.name}: {key} {ip} is not a host address of SUBNET {subnet}")
    if gateway == caddy:
        raise SiteError(f"{path.name}: CADDY_IP must not be the GATEWAY")
    if not dynamic.subnet_of(subnet):
        raise SiteError(f"{path.name}: DYNAMIC_RANGE {dynamic} is not inside SUBNET {subnet}")
    for key, ip in (("GATEWAY", gateway), ("CADDY_IP", caddy)):
        if ip in dynamic:  # else whoever starts first takes it
            raise SiteError(f"{path.name}: DYNAMIC_RANGE {dynamic} holds {key} {ip}")
    return Site(name, subnet, gateway, caddy, dynamic)


def read_sites(folder: Path) -> list[Site]:
    if not folder.is_dir():
        raise SiteError(f"no sites folder at {folder} (README.md, section 2)")
    nets, blocks = set(), set()
    for p in sorted(folder.iterdir()):
        if p.suffix not in (".caddy", ".net") or not SITE.fullmatch(p.stem) or not p.is_file() or p.is_symlink():
            raise SiteError(
                f"{p.name}: only <site>.caddy and <site>.net files belong in {folder} (a site name is lower-case"
                " letters, digits and '-', a letter first; no folder, no link)"
            )
        (nets if p.suffix == ".net" else blocks).add(p.stem)
    for name in sorted(nets ^ blocks):
        have, lack = (".net", ".caddy") if name in nets else (".caddy", ".net")
        raise SiteError(f"{name}{have} has no {name}{lack}: a site is both files")
    sites = [read_net(folder / f"{name}.net") for name in sorted(nets)]
    for i, a in enumerate(sites):
        for b in sites[i + 1 :]:
            if a.subnet.overlaps(b.subnet):
                raise SiteError(f"{a.name}.net and {b.name}.net: SUBNET {a.subnet} and {b.subnet} overlap")
    return sites


def compose(sites: list[Site], project: str) -> dict:  # type: ignore[type-arg]
    """Caddy on each site's network at its fixed address; the networks are made by edge.sh, outside the project, so a
    project's own compose file can join its one, and `down` here never removes one a project still uses."""
    return {
        "services": {
            "caddy": {"networks": {s.network(project): {"ipv4_address": str(s.caddy_ip)} for s in sites}},
        },
        "networks": {s.network(project): {"external": True, "name": s.network(project)} for s in sites},
    }


def main(argv: list[str]) -> int:
    if len(argv) != 3 or argv[0] not in ("networks", "compose"):
        print(__doc__.split("Usage (by edge.sh):")[1], file=sys.stderr)
        return 2
    what, folder, project = argv
    if not PROJECT.fullmatch(project):
        print(f"edge: EDGE_PROJECT {project!r} must be lower-case letters, digits, '-' and '_'", file=sys.stderr)
        return 1
    try:
        sites = read_sites(Path(folder))
    except SiteError as e:
        print(f"edge: refused: {e}", file=sys.stderr)
        return 1
    if what == "networks":
        for s in sites:
            print(s.network(project), s.subnet, s.gateway, s.dynamic)
    else:
        print(json.dumps(compose(sites, project), indent=2))  # JSON is YAML: compose reads it on its standard input
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
