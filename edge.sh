#!/bin/sh
# The server's shared HTTPS front (README.md): one Caddy for every project on the server.
#   edge/edge.sh add <site> <file.caddy> <file.net>   put a site in (or change it), after checking every site with it
#                                                      and making its network; then as `up`. Nothing changes if a
#                                                      step refuses. Exit 3: refused because the sites already there
#                                                      are refused, the new one alone is accepted (README, section 4)
#   edge/edge.sh remove <site>                         take a site out, then as `up`
#   edge/edge.sh up                                    check the sites, make each site's network, start Caddy or
#                                                      reload it (the other sites keep their connections)
#   edge/edge.sh check                                 only the checks of `up`
#   edge/edge.sh status                                the container and the sites
#   edge/edge.sh down                                  stop Caddy: EVERY site stops answering
# One command at a time (two projects starting together at a boot): add, remove and up wait for each other.
# Settings: the shell's EDGE_* values, else EDGE_DIR/edge.env (read as text, EDGE_* lines only), else the defaults
# (edge/edge.env.example). EDGE_DIR is /srv/edge unless the shell says otherwise. Needs Docker with Compose v2 and
# python3 (edge/sites.py).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
EDGE_DIR=${EDGE_DIR:-/srv/edge}

if [ -f "$EDGE_DIR/edge.env" ]; then
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in "" | "#"*) continue ;; esac
    name=${line%%=*}
    if ! printf '%s\n' "$name" | grep -Eq '^EDGE_[A-Z_]+$' || [ "$name" = "$line" ] || [ "$name" = EDGE_DIR ]; then
      echo "edge: $EDGE_DIR/edge.env: only EDGE_NAME=value lines (not EDGE_DIR), not: $line" >&2
      exit 1
    fi
    eval "set_here=\${$name+x}" # the shell's own value wins, as with Compose
    [ -n "$set_here" ] || export "$name=${line#*=}"
  done <"$EDGE_DIR/edge.env"
fi
export EDGE_PROJECT="${EDGE_PROJECT:-edge}"
export EDGE_SITES_DIR="${EDGE_SITES_DIR:-$EDGE_DIR/sites}"
image=${EDGE_CADDY_IMAGE:-caddy:2.11.9-alpine}

# Compose with the project's name and no file, from /: for the commands that work on the container already there.
running() { (cd / && env -u COMPOSE_FILE docker compose -p "$EDGE_PROJECT" "$@"); }

# Each site's network, made outside the compose project (so a project's own compose file joins it as external, and
# `down` never removes one that a project still uses); one already there must have the site's addresses.
networks() { # <sites dir> [make [<file listing the networks made>]]
  # Each step ends the command at its first failure by itself (`exit`), not by `set -e`: these run inside conditions.
  lines=$(python3 "$here/sites.py" networks "$1" "$EDGE_PROJECT") || exit 1
  [ -n "$lines" ] || return 0
  printf '%s\n' "$lines" | while read -r net subnet gateway range; do
    if found=$(docker network inspect -f '{{range .IPAM.Config}}{{.Subnet}} {{.Gateway}} {{.IPRange}}{{end}}' \
      "$net" 2>/dev/null); then
      [ "$found" = "$subnet $gateway $range" ] || {
        echo "edge: refused: network $net exists with '$found', its .net file says '$subnet $gateway $range':" \
          "stop what uses it and 'docker network rm $net', or write its addresses in the .net file" >&2
        exit 1
      }
    elif [ "${2:-}" = make ]; then
      docker network create --driver bridge --subnet "$subnet" --gateway "$gateway" --ip-range "$range" \
        --label org.edge.project="$EDGE_PROJECT" "$net" >/dev/null || exit 1
      [ -z "${3:-}" ] || echo "$net" >>"$3"
      echo "edge: made network $net ($subnet)"
    fi
  done
}

# The whole configuration as Caddy reads it, in a container of its own with no network: a site that would stop Caddy
# (a typing error, a name another site has) is refused here, and the running Caddy keeps the sites it has.
validate() { # <sites dir>
  python3 "$here/sites.py" networks "$1" "$EDGE_PROJECT" >/dev/null || exit 1
  out=$(docker run --rm --network none --read-only --cap-drop ALL --security-opt no-new-privileges:true \
    --tmpfs /tmp --tmpfs /data --tmpfs /config \
    -v "$here/Caddyfile:/etc/caddy/Caddyfile:ro" -v "$1:/etc/caddy/sites:ro" \
    "$image" caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile 2>&1) || {
    printf '%s\n' "$out" | grep -v '"level":"info"' >&2
    echo "edge: refused: Caddy does not accept the sites above" >&2
    exit 1
  }
}

up() {
  [ -d "$EDGE_SITES_DIR" ] || { echo "edge: no sites folder $EDGE_SITES_DIR (README.md, section 2)" >&2; exit 1; }
  validate "$EDGE_SITES_DIR"
  networks "$EDGE_SITES_DIR" make
  # The certificates' volume, outside the project (README.md, section 1): kept if there, made on a first start.
  docker volume create "${EDGE_DATA_VOLUME:-edge-caddy-data}" >/dev/null
  override=$(python3 "$here/sites.py" compose "$EDGE_SITES_DIR" "$EDGE_PROJECT")
  out=$(printf '%s\n' "$override" |
    docker compose -p "$EDGE_PROJECT" -f "$here/compose.yml" -f - up --detach --no-build --quiet-pull 2>&1) || {
    printf '%s\n' "$out" >&2
    echo "edge: docker compose could not start Caddy with these sites (above)" >&2
    return 1
  }
  printf '%s\n' "$out" |
    grep -v -E '^ *(Container|Network|Volume) .* (Running|Started|Created|Recreated|Creating|Starting|Waiting|Healthy)$' || true
  id=$(running ps -q caddy)
  [ -n "$id" ] || { echo "edge: Caddy did not start: docker compose -p $EDGE_PROJECT logs caddy" >&2; return 1; }
  # Just started: the reload finds the same configuration and changes nothing. Running: the sites change in place.
  docker exec "$id" caddy reload --config /etc/caddy/Caddyfile --adapter caddyfile \
    --address unix//run/caddy/admin.sock >/dev/null 2>&1 || {
    echo "edge: Caddy refused the reload (docker compose -p $EDGE_PROJECT logs caddy): it keeps its earlier sites" >&2
    return 1
  }
  python3 "$here/sites.py" networks "$EDGE_SITES_DIR" "$EDGE_PROJECT" | sed "s#^$EDGE_PROJECT-##; s# .*##" |
    tr '\n' ' ' | sed 's#^#edge: serving #; s# $#\n#'

}

# A copy of the sites folder with one site changed, checked whole and its networks made, then moved in place file by
# file (same file system, so each move is atomic), then as `up`. When `up` fails, the site's earlier files go back,
# the networks made for it are removed, and `up` runs again with the folder as it was. The copy is in a folder only
# its owner enters (a handed-over file is never readable by others there); Caddy's check gets its inner folder.
change() { # <site> <file.caddy or -> <file.net or ->  ("-": remove the site)
  site=$1
  printf '%s\n' "$site" | grep -Eq '^[a-z][a-z0-9-]{0,30}$' || { echo "edge: bad site name '$site'" >&2; exit 2; }
  mkdir -p "$EDGE_SITES_DIR"
  work=$(mktemp -d "$EDGE_DIR/.stage.XXXXXX") # mode 700
  trap 'rm -rf "$work"' EXIT
  mkdir -m 755 "$work/sites" "$work/before" "$work/alone"
  stage=$work/sites
  for f in "$EDGE_SITES_DIR"/*; do [ ! -e "$f" ] || cp -p "$f" "$stage/"; done
  for f in "$EDGE_SITES_DIR/$site.caddy" "$EDGE_SITES_DIR/$site.net"; do [ ! -e "$f" ] || cp -p "$f" "$work/before/"; done
  if [ "$2" = - ]; then
    rm -f "$stage/$site.caddy" "$stage/$site.net"
  else
    cp "$2" "$stage/$site.caddy" && cp "$3" "$stage/$site.net"
    cp "$2" "$work/alone/$site.caddy" && cp "$3" "$work/alone/$site.net"
    chmod 644 "$stage/$site.caddy" "$stage/$site.net" "$work/alone/$site.caddy" "$work/alone/$site.net"
  fi
  if ! (validate "$stage" && networks "$stage") ; then
    # Whose refusal: when the sites already there are refused without this change and the new site alone is
    # accepted, the new site is not the cause (exit 3: a project's start may then go on with a warning).
    if [ "$2" != - ] && ! (validate "$EDGE_SITES_DIR" && networks "$EDGE_SITES_DIR") >/dev/null 2>&1 &&
      (validate "$work/alone" && networks "$work/alone") >/dev/null 2>&1; then
      echo "edge: refused because the sites already in $EDGE_SITES_DIR are refused (above), not because of" \
        "$site, which alone is accepted: nothing changed ('edge.sh check' names the cause)" >&2
      exit 3
    fi
    exit 1
  fi
  networks "$stage" make "$work/made" || { remove_made "$work/made"; exit 1; }
  if [ "$2" = - ]; then
    rm -f "$EDGE_SITES_DIR/$site.caddy" "$EDGE_SITES_DIR/$site.net"
  else
    mv -f "$stage/$site.net" "$EDGE_SITES_DIR/$site.net"
    mv -f "$stage/$site.caddy" "$EDGE_SITES_DIR/$site.caddy"
  fi
  # A process of its own, so that its every step stops it at the first failure (set -e), under this lock.
  if EDGE_LOCKED=1 "$here/edge.sh" up; then return 0; fi
  echo "edge: putting $site back as it was" >&2
  rm -f "$EDGE_SITES_DIR/$site.caddy" "$EDGE_SITES_DIR/$site.net"
  for f in "$work/before"/*; do [ ! -e "$f" ] || mv -f "$f" "$EDGE_SITES_DIR/"; done
  remove_made "$work/made"
  EDGE_LOCKED=1 "$here/edge.sh" up >/dev/null ||
    echo "edge: Caddy could not start again with the sites as they were (edge.sh up)" >&2
  exit 1
}

remove_made() { # <file listing the networks made>: removed when nothing uses them
  [ ! -f "$1" ] || while read -r net; do docker network rm "$net" >/dev/null 2>&1 || true; done <"$1"
}

# One command at a time: a lock file in EDGE_DIR, held until the command ends.
lock() {
  exec 9>>"$EDGE_DIR/.lock"
  flock 9
}

case "${1:-}" in
  add)
    [ $# -eq 4 ] || { echo "usage: edge/edge.sh add <site> <file.caddy> <file.net>" >&2; exit 2; }
    # A link is refused: what it points to could be a file its user may not read, copied where others could.
    for f in "$3" "$4"; do
      { [ -f "$f" ] && [ ! -L "$f" ]; } || { echo "edge: $f is not a plain file (a link is refused)" >&2; exit 2; }
    done
    lock
    change "$2" "$3" "$4"
    ;;
  remove)
    [ $# -eq 2 ] || { echo "usage: edge/edge.sh remove <site>" >&2; exit 2; }
    lock
    change "$2" - -
    net="$EDGE_PROJECT-$2"
    # Left when a project's container still uses it: that project's stop frees it, then `docker network rm`.
    ! docker network inspect "$net" >/dev/null 2>&1 || docker network rm "$net" >/dev/null 2>&1 ||
      echo "edge: network $net still in use, left as it is" >&2
    ;;
  up)
    [ -n "${EDGE_LOCKED:-}" ] || lock # add and remove run it under their own lock
    up
    ;;
  check)
    validate "$EDGE_SITES_DIR"
    networks "$EDGE_SITES_DIR"
    echo "edge: the sites in $EDGE_SITES_DIR are accepted"
    ;;
  status)
    running ps
    echo "sites in $EDGE_SITES_DIR:"
    ls "$EDGE_SITES_DIR" 2>/dev/null || echo "  (no folder)"
    ;;
  down) running down ;; # never --volumes, which would not reach the certificates anyway (external volume)
  *)
    echo "usage: edge/edge.sh add <site> <file.caddy> <file.net> | remove <site> | up | check | status | down" >&2
    exit 2
    ;;
esac
