# Shared front

One HTTPS front (Caddy) for every project on a server. It holds ports 80 and 443 and gets a certificate for each
site's names. Each project keeps its own names in its own site file, outside every project's repository. Stopping or
changing one project leaves the others served.

Nothing in this repository names a project or a server: each project brings its own site.

## 1. What it is

| Part | What it does |
|---|---|
| `compose.yml` | Caddy in its own compose project (`EDGE_PROJECT`, default `edge`), ports 80 and 443 |
| `Caddyfile` | What every site shares: HTTP/1.1 and HTTP/2, the slow-client timeouts, then `import sites/*.caddy` |
| `sites.py` | Reads the sites folder and refuses what Caddy could not serve safely (section 3) |
| `edge.sh` | `add`, `remove`, `up`, `check`, `status`, `down` (section 4) |

The parts that live on the server, outside any repository:

| Path (default) | What |
|---|---|
| `/srv/edge/sites/` | One site = `<site>.caddy` and `<site>.net` |
| `/srv/edge/edge.env` | Optional settings (`edge.env.example`) |
| Docker volume `edge-caddy-data` | Every site's certificates and keys (`EDGE_DATA_VOLUME`). Outside the compose project: no `down --volumes` deletes it. A server that ran a Caddy of its own before names that one's volume here, so its certificates stay valid and nothing is asked again |
| Docker networks `edge-<site>` | One per site, made by `edge.sh` from `<site>.net` |

## 2. Install it on a server (once)

As the user who runs Docker's root engine:

```sh
cd ~ && git clone https://github.com/Sheo42/shared_front_pub.git shared-front
sudo install -d -o "$USER" -g "$USER" -m 755 /srv/edge /srv/edge/sites
```

Nothing starts yet: the first project's start adds its site and starts Caddy (section 4).

## 3. A site

A site is two files with the same name: lower-case letters, digits and `-`, a letter first.

**`<site>.caddy`**: the site's own Caddy blocks. Its names, its certificate authority, its headers and limits, where
it proxies to. Prefix every snippet with the site's name (`(mysite_front)`): snippets are shared by every file.

```caddy
app.example.org {
	tls {
		ca https://acme-v02.api.letsencrypt.org/directory
	}
	header Strict-Transport-Security "max-age=31536000"
	reverse_proxy 172.31.252.1:8100
	log
}
```

**`<site>.net`**: the site's own Docker network. Only Caddy and that site's service share it, so one site's
containers can never reach another site's.

```sh
SUBNET=172.31.252.0/29        # private, no other site's
GATEWAY=172.31.252.1          # in SUBNET
CADDY_IP=172.31.252.2         # Caddy's fixed address: the one proxy the site's service believes
DYNAMIC_RANGE=172.31.252.4/30 # Docker's other addresses: must hold neither GATEWAY nor CADDY_IP
```

`sites.py` refuses any other file in the folder (it is mounted into Caddy whole), a file without its pair, a link, a
subnet that overlaps another site's, and addresses outside their subnet. `edge.sh` then runs `caddy validate` on the
whole folder, in a throwaway container with no network, and makes the site's network. A site that would stop Caddy,
such as the same site address as another site's, or a network Docker refuses, is refused, and the running Caddy
keeps the sites it has.

**These checks stop mistakes, not a hostile site.** Nothing reads what a `.caddy` file does. A site file accepted
by these checks can still answer plain HTTP for another site's name (`http://<name>` is another site address to
Caddy), proxy to another site's service from Caddy's own address with any `X-Forwarded-For` it likes, or serve the
certificates' volume and the admin socket. So read a site file that someone hands over before adding it (section 6,
item 1).

**Where the proxy goes.** Always an address, never a container name: Caddy is on every site's network, and a name
could be answered by another site's container.

1. **A project on the same Docker engine**: its service joins the network `edge-<site>` as external,
   at a fixed address outside `DYNAMIC_RANGE`, and the site proxies to that address.

   ```yaml
   services:
     web:
       networks:
         edge: { ipv4_address: 172.31.250.3 }
   networks:
     edge: { external: true, name: edge-mysite }
   ```

2. **A project on its own user and rootless engine: not ready, a plan to try first.** The idea: its service
   publishes its port on the site network's `GATEWAY` address (`ports: ["172.31.252.1:8100:8000"]`), and the site
   proxies to `GATEWAY:port`. Assumptions, 2026-11-29, not yet tried: RootlessKit opens a published port on the
   host's own address, so the gateway address works once the network exists. What is known to be missing:
   - **who reaches that port decides everything.** The gateway address is the server's own: with no host firewall,
     every container of every network of the root engine reaches it, and every local user. Behind RootlessKit the
     service sees every connection from the engine's helper, so it cannot tell Caddy from anyone else, and cannot
     believe `X-Forwarded-For` from Caddy only;
   - so it needs a host firewall rule that lets in Caddy's address only, to that address and port, on that site's
     bridge only; a firewall that refuses incoming traffic by default refuses Caddy too until that rule exists, and a
     wide rule opens the port to every container. Docker names a bridge anew each time a network is made, so the
     rule also needs a fixed bridge name, which `edge.sh` does not give yet;
   - its user cannot run `edge.sh` (it has no root engine), so the root engine's user adds its site, and the network
     must exist before the project starts;
   - its user also needs an outgoing firewall rule by owner (`-m owner --uid-owner <user>`, REJECT to Docker's
     private ranges), so it cannot reach another project's containers through the server.

## 4. Commands

Run as the user of the root engine, from the clone:

| Command | What it does |
|---|---|
| `./edge.sh add <site> <file.caddy> <file.net>` | Puts a site in, or changes it. It checks every site with the new one and makes its network first, and nothing changes if a step refuses: if starting Caddy then fails, the site's earlier files go back. Then as `up`. Exit 3: refused because the sites already in the folder are refused (a stray file, another site that a new Caddy image refuses), while the new site alone is accepted |
| `./edge.sh remove <site>` | Takes a site out, then as `up`, then removes its network if nothing uses it |
| `./edge.sh up` | Checks the sites, makes each site's network, starts Caddy or reloads it |
| `./edge.sh check` | Only the checks |
| `./edge.sh status` | The container and the site files |
| `./edge.sh down` | Stops Caddy: **every** site stops answering |

`add`, `remove` and `up` take a lock (`$EDGE_DIR/.lock`): two projects starting together wait for each other.

A site whose content changes is reloaded in place: the other sites keep their connections. Adding or removing a site
changes Caddy's networks, so Docker recreates the container: every site pauses for about a second.

**How a project adds its names.** Its start script writes its two files (from its own settings), then runs
`edge.sh add` before starting its own containers. Every project's start does the same, so whichever
starts first after a reboot starts Caddy, and nothing comes back by itself (`restart: "no"`). A start may go on,
with a warning, when `add` exits 3: Caddy then keeps the sites it has (none, if it was not running). Stopping a project
leaves its site in place: its names answer 502 until it starts again. `edge.sh remove` takes the names out.

## 5. Settings

The shell's `EDGE_*` values win, then `/srv/edge/edge.env` (read as text, `EDGE_NAME=value` lines only), then the
defaults. `EDGE_DIR` (default `/srv/edge`) is read from the shell only.

| Setting | Default | What |
|---|---|---|
| `EDGE_DIR` | `/srv/edge` | The server folder: `edge.env` and, by default, the sites |
| `EDGE_SITES_DIR` | `$EDGE_DIR/sites` | The sites folder |
| `EDGE_PROJECT` | `edge` | Caddy's compose project, and the prefix of each site's network (`edge-<site>`) |
| `EDGE_BIND` | `0.0.0.0` | The address of ports 80 and 443 |
| `EDGE_HTTP_PORT`, `EDGE_HTTPS_PORT` | `80`, `443` | The ports (a test uses its own) |
| `EDGE_DATA_VOLUME` | `edge-caddy-data` | The certificates' volume (section 1) |
| `EDGE_CADDY_IMAGE` | `caddy:2.11.9-alpine` | Caddy's image, also used by `check` |
| `EDGE_LOG_MAX_SIZE`, `EDGE_LOG_FILES` | `10m`, `5` | Caddy's log, kept small |

## 6. Security

1. **The site files are trusted as much as Caddy.** A site file can make Caddy do anything Caddy can do, including
   serving files from the certificates' volume, the admin socket, or another site's traffic (section 3): the checks
   do not stop that. Only the root engine's user writes in `/srv/edge/sites`. Another project's user hands its two
   files over (plain files: a link is refused), and the root engine's user reads them, then runs `edge.sh add`.
2. **Caddy has nothing else**: no Linux capability but binding ports 80 and 443, no new privileges, a read-only file
   system except its two volumes and two small memory folders. Its admin API is a socket inside the container only,
   used by `edge.sh up` through `docker exec`, and never a port.
3. **One network per site**: one site's containers cannot reach another site's network, and no site's service is
   reachable from the internet except through Caddy. Caddy itself is on every network, so a site file can reach
   every site's service (item 1).
4. **Every site's requests are in one log** (`docker compose -p edge logs caddy`). A project that reads that log, such
   as a status page, keeps only the lines about its own names.
5. **The internet reaches ports 80 and 443 only** through this setup: the server's firewall decides the rest. A
   firewall that filters Docker's published ports (its `DOCKER-USER` chain) is worth having, since Docker's ports go
   around a host firewall such as `ufw`.

## 7. Tests

`python3 -m pytest tests` (the site checks) and `tests/integration.sh` (needs Docker: two sites served on test ports
with Caddy's own test authority, refused sites, networks and links that change no file, the exit 3, a reload
without a restart). CI runs both on GitHub's runner.
