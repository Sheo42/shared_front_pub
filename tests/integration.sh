#!/bin/sh
# The shared front end to end (README.md, section 7): two sites on test ports with Caddy's own test authority, one
# proxied to a container on its site network, a site Caddy refuses, a change reloaded without a restart, a removal.
# Needs Docker with Compose v2, python3 and curl. Always removes what it made.
set -eu
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
export EDGE_DIR="$work" EDGE_PROJECT=edge-test EDGE_BIND=127.0.0.1 EDGE_HTTP_PORT="${TEST_HTTP_PORT:-18080}"
export EDGE_HTTPS_PORT="${TEST_HTTPS_PORT:-18443}" EDGE_DATA_VOLUME=edge-test-data
edge() { "$here/edge.sh" "$@"; }
cleanup() {
  status=$?
  [ "$status" -eq 0 ] || docker compose -p "$EDGE_PROJECT" logs --no-color --tail 40 caddy 2>/dev/null || true
  docker rm -f edge-test-upstream >/dev/null 2>&1 || true
  docker network rm edge-test-other >/dev/null 2>&1 || true
  (cd / && docker compose -p "$EDGE_PROJECT" down) >/dev/null 2>&1 || true
  for n in a b c d; do docker network rm "$EDGE_PROJECT-$n" >/dev/null 2>&1 || true; done
  docker volume rm "$EDGE_DATA_VOLUME" >/dev/null 2>&1 || true
  rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT
fail() { echo "FAIL  $*"; exit 1; }
net() { printf 'SUBNET=172.30.%s.0/29\nGATEWAY=172.30.%s.1\nCADDY_IP=172.30.%s.2\nDYNAMIC_RANGE=172.30.%s.4/30\n' "$1" "$1" "$1" "$1"; }
get() { # name path -> "code body"
  curl -s --noproxy '*' --cacert "$work/root.crt" --resolve "$1:$EDGE_HTTPS_PORT:127.0.0.1" \
    -w ' %{http_code}' "https://$1:$EDGE_HTTPS_PORT$2"
}

# edge.sh makes the volume itself
mkdir -p "$work/sites" "$work/in"
net 241 >"$work/in/a.net"
printf 'a.example.test {\n\ttls internal\n\theader Strict-Transport-Security "max-age=60"\n\treverse_proxy 172.30.241.3:8080\n}\n' >"$work/in/a.caddy"
edge add a "$work/in/a.caddy" "$work/in/a.net"
docker run -d --rm --name edge-test-upstream --network "$EDGE_PROJECT-a" --ip 172.30.241.3 \
  "${EDGE_CADDY_IMAGE:-caddy:2.11.9-alpine}" caddy respond --listen :8080 "site a" >/dev/null
id=$(docker compose -p "$EDGE_PROJECT" ps -q caddy)
deadline=$(($(date +%s) + 30))
until docker exec "$id" test -f /data/caddy/pki/authorities/local/root.crt; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "no test authority after 30 s"; sleep 1
done
docker exec "$id" cat /data/caddy/pki/authorities/local/root.crt >"$work/root.crt"
deadline=$(($(date +%s) + 30))
until [ "$(get a.example.test / 2>/dev/null)" = "site a 200" ]; do
  [ "$(date +%s)" -lt "$deadline" ] || fail "site a not served: $(get a.example.test / || true)"; sleep 1
done
echo "ok    a site proxied to a container on its own network, over HTTPS"
curl -s --noproxy '*' --resolve "a.example.test:$EDGE_HTTPS_PORT:127.0.0.1" -D - -o /dev/null --cacert "$work/root.crt" \
  "https://a.example.test:$EDGE_HTTPS_PORT/" | grep -qi '^strict-transport-security: max-age=60' || fail "no HSTS"
code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --resolve "a.example.test:$EDGE_HTTP_PORT:127.0.0.1" \
  "http://a.example.test:$EDGE_HTTP_PORT/x")
[ "$code" = 308 ] || fail "plain HTTP gives $code, not a redirect"
echo "ok    the site's own headers, and plain HTTP only redirects"

[ "$(docker inspect -f '{{.HostConfig.ReadonlyRootfs}} {{.HostConfig.CapDrop}} {{.HostConfig.CapAdd}}' "$id")" = \
  "true [ALL] [CAP_NET_BIND_SERVICE]" ] || fail "Caddy is not locked down: $(docker inspect -f '{{.HostConfig}}' "$id")"
ports=$(docker port "$id" | sort | tr '\n' ' ')
[ "$ports" = "443/tcp -> 127.0.0.1:$EDGE_HTTPS_PORT 80/tcp -> 127.0.0.1:$EDGE_HTTP_PORT " ] || fail "ports: $ports"
echo "ok    Caddy read-only, no capability but binding, its two ports only"

net 242 >"$work/in/b.net"
printf 'b.example.test {\n\ttls internal\n\trespond "site b"\n}\n' >"$work/in/b.caddy"
edge add b "$work/in/b.caddy" "$work/in/b.net" >/dev/null
[ "$(get b.example.test /)" = "site b 200" ] || fail "site b not served"
[ "$(get a.example.test /)" = "site a 200" ] || fail "site a lost when b came"
echo "ok    a second site, on its own network, the first one kept"

net 243 >"$work/in/c.net"
printf 'a.example.test {\n\ttls internal\n\trespond "taken"\n}\n' >"$work/in/c.caddy"
if edge add c "$work/in/c.caddy" "$work/in/c.net" 2>"$work/refused"; then fail "a site taking a's name was accepted"; fi
grep -q 'ambiguous site definition' "$work/refused" || fail "refused without Caddy's reason: $(cat "$work/refused")"
[ ! -e "$work/sites/c.caddy" ] || fail "the refused site was left in the folder"
[ "$(get a.example.test /)" = "site a 200" ] || fail "site a lost after a refused site"
echo "ok    a site taking another's name is refused, and nothing changes"

touch "$work/sites/notes.txt"
if edge up 2>/dev/null; then fail "a stray file in the sites folder was accepted"; fi
net 244 >"$work/in/d.net"
printf 'd.example.test {\n\ttls internal\n\trespond "site d"\n}\n' >"$work/in/d.caddy"
status=0
edge add d "$work/in/d.caddy" "$work/in/d.net" 2>"$work/refused" || status=$?
[ "$status" = 3 ] || fail "a good site refused for another's fault exits $status, not 3: $(cat "$work/refused")"
[ ! -e "$work/sites/d.caddy" ] || fail "the site refused for another's fault was put in the folder"
rm "$work/sites/notes.txt"
echo "ok    a file other than a site's is refused, and a good site refused for it says so (exit 3)"

# A network Docker refuses (it overlaps a network that is no site's) or a site's network with other addresses: refused
# before any file moves, and the next start still works.
docker network create --subnet 172.30.245.0/24 edge-test-other >/dev/null
net 245 >"$work/in/d.net"
if edge add d "$work/in/d.caddy" "$work/in/d.net" 2>"$work/refused"; then fail "an overlapping network was accepted"; fi
{ [ ! -e "$work/sites/d.caddy" ] && [ ! -e "$work/sites/d.net" ]; } || fail "a site whose network Docker refused was left"
net 246 >"$work/in/a2.net"
if edge add a "$work/in/a.caddy" "$work/in/a2.net" 2>"$work/refused"; then fail "a's network changed in place"; fi
grep -q "172.30.241.0/29" "$work/sites/a.net" || fail "a's .net file was changed by a refused add"
edge up >/dev/null || fail "the start fails after a refused network"
[ "$(get a.example.test /)" = "site a 200" ] || fail "site a lost after a refused network"
echo "ok    a network Docker or the site's own refuses changes no file, and the next start works"

ln -s "$work/in/a.caddy" "$work/in/link.caddy"
if edge add d "$work/in/link.caddy" "$work/in/d.net" 2>/dev/null; then fail "a link was accepted"; fi
echo "ok    a handed-over link is refused"

id=$(docker compose -p "$EDGE_PROJECT" ps -q caddy) # adding a site recreated it (a network more)
started=$(docker inspect -f '{{.State.StartedAt}}' "$id")
printf 'b.example.test {\n\ttls internal\n\trespond "site b v2"\n}\n' >"$work/in/b.caddy"
edge add b "$work/in/b.caddy" "$work/in/b.net" >/dev/null
[ "$(get b.example.test /)" = "site b v2 200" ] || fail "site b's change not served"
[ "$(docker inspect -f '{{.State.StartedAt}}' "$id")" = "$started" ] || fail "a site's change restarted Caddy"
echo "ok    a site's change is reloaded without a restart"

edge remove b >/dev/null
code=$(curl -s --noproxy '*' -o /dev/null -w '%{http_code}' --cacert "$work/root.crt" \
  --resolve "b.example.test:$EDGE_HTTPS_PORT:127.0.0.1" "https://b.example.test:$EDGE_HTTPS_PORT/" || true)
[ "$code" = 000 ] || fail "site b still answers ($code) after its removal"
! docker network inspect "$EDGE_PROJECT-b" >/dev/null 2>&1 || fail "site b's network left"
[ "$(get a.example.test /)" = "site a 200" ] || fail "site a lost after b's removal"
echo "ok    a site removed, with its network; the other kept"
