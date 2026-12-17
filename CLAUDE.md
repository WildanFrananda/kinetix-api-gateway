# CLAUDE.md — kinetix-api-gateway

The workspace `AGENTS.md` holds the stack and the verification commands; `README.md` holds the route table. This
file holds architectural context (note: Kong Gateway has been retired in favor of Envoy configured via
`config/envoy.pkl` and `config/envoy/*.pkl`, so legacy `gateway.pkl` / `kong` mentions in historical sections
below map to the Envoy filter equivalents).

## One image, every environment: what the environment supplies

`bin/entrypoint.sh` renders `config/envoy.pkl` when the container starts. Lab and production run the same digest
and differ only in these values, all required unless marked:

| Variable | Pkl property | What it is |
| :--- | :--- | :--- |
| `KINETIX_IDENTITY_JWT_PUBLIC_KEY_B64` | `identityJwtPublicKey` | identity's public key, base64 PEM |
| `KINETIX_JWT_ISSUER` | `jwtIssuer` | the one issuer the `jwt` plugin trusts |
| `KINETIX_GATEWAY_CORS_ORIGINS` | `corsOrigins` | must be set; empty leaves the `cors` plugin out |
| `KINETIX_GATEWAY_STAFF_RANGES` | `staffRanges` | comma-separated addresses or CIDRs the admin-only routes accept |
| `KINETIX_PUBLIC_API_HOST` | `publicApiHost` | the host this gateway serves (`host` or `host:port`), named by `security.txt` |
| `KINETIX_BACKOFFICE_HOST` | `backofficeHost` | the backoffice's staff-gated TLS host (`host`, or `host:port` in the lab), whose `/bff/` goes to the edge; a name, never an address: `backoffice.kinetix.internal` in production, the WireGuard face, and `backoffice.localhost:8443` in the lab |
| `KINETIX_BACKOFFICE_TLS_CERT_B64` | `backofficeTlsCertFile` | the backoffice host's certificate, base64 PEM, issued by our own CA (infra `docs/BACKOFFICE-TUNNEL-NAME.md`) |
| `KINETIX_BACKOFFICE_TLS_KEY_B64` | `backofficeTlsKeyFile` | its private key, base64 PEM (PKCS#8) |
| `KINETIX_BACKOFFICE_ONION_HOST` | `backofficeOnionHost` | the backoffice's onion address (56 base32 characters and `.onion`), served on the onion listeners only |
| `KINETIX_BACKOFFICE_ONION_TLS_CERT_B64` | `backofficeOnionTlsCertFile` | the onion address's certificate, base64 PEM, issued by our own CA (infra `docs/BACKOFFICE-ONION-TLS.md`) |
| `KINETIX_BACKOFFICE_ONION_TLS_KEY_B64` | `backofficeOnionTlsKeyFile` | its private key, base64 PEM (PKCS#8) |
| `KINETIX_SELLER_HOST` | `sellerHost` | the seller web app's host, the same way |
| `KINETIX_STORAGE_HOST` (optional) | `storageHost` | the object store's host; empty renders no storage route |
| `KINETIX_GATEWAY_MAX_HEAP_MIB` (optional, default `768`) | `maxHeapMiB` | Envoy `overload_manager` `fixed_heap` ceiling in MiB (`>= 64`); triggers progressive shedding (`shrink_heap` 75%, `disable_http_keepalive` 80%, `stop_accepting_requests` 85%, `stop_accepting_connections` 90%) before kernel OOM |
| `KINETIX_GATEWAY_MAX_DOWNSTREAM_CONNECTIONS` (optional, default `8000`) | `maxDownstreamConnections` | Envoy `global_downstream_max_connections` cap (`>= 100`); `status_http` sets `ignore_global_conn_limit = true` so `/ready` and `/metrics` survive connection floods |

## Upstream circuit breakers and connect timeouts

Every cluster in `config/envoy/Clusters.pkl` defines explicit `DEFAULT`-priority `circuit_breakers` with `track_remaining = true` (replacing Envoy's uniform 1024 default) and tight intra-cluster `connect_timeout` (`1s` on `envoy_admin`, `2s` on all service clusters) so upstream spikes shed immediately with `503 UO` instead of accumulating pending connections in Envoy heap:

| Tier | Clusters | `max_connections` / `max_pending_requests` / `max_requests` / `max_retries` |
| :--- | :--- | :--- |
| Edge fan-in | `edge_service` | `2048 / 512 / 2048 / 3` |
| Realtime sockets | `matching_merchant_socket`, `matching_events_socket` | `1024 / 128 / 1024 / 3` |
| High-throughput async | `identity_service`, `search_service`, `pricing_service`, `order_service` (+ canaries) | `512 / 256 / 512 / 3` |
| Standard HTTP / storage | `payment_service` (+ canary), `matching_service`, `backoffice_app`, `storage_service` | `256 / 128 / 256 / 3` |
| Worker-pool services | `catalog_service`, `warehouse_service`, `notification_service`, `notary_service`, `seal_service` | `128 / 64 / 128 / 3` |
| Strict worker-pool services | `review_service`, `quantum_service` | `64 / 32 / 64 / 3` |
| Local admin | `envoy_admin` (`127.0.0.1:9901`, `connect_timeout: 1s`) | `32 / 16 / 32 / 0` |

There is no default staff range anywhere: the entrypoint refuses to start without one, `pkl eval` fails without
the property, and the Dockerfile's build step and CI both assert that a render without it fails. The Pkl type
refuses an empty list, anything that does not look like an IPv4 or IPv6 address or CIDR, and every `/0`, so a
typo cannot open the gate to everyone; Kong's own schema refuses at start what the loose IPv6 pattern lets
through. The values live in `kinetix-infrastructure` (lab compose; production's
`deploy/prod/platform.env`, through `compose.prod.yaml`), not in this public repository.

The browser-app hosts work the same way: no default, the entrypoint refuses to start without any of the three,
and the build step and both CIs assert that a render without one fails. Pkl also refuses a `:443` suffix (the
browser's `Host` carries no port there, and the edge's origin would be wrong), an onion address that is not
exactly 56 lowercase base32 characters and `.onion` (no scheme, no port), a backoffice host that is an IPv4
address (with or without a port; below, "The backoffice host's own certificate"), and a backoffice, onion, seller,
public API, storage or internal host name used twice: two of them on one name would let one host's routes
shadow the other's. That refusal prints every host but the onion address, which stays out of logs.

The onion's and the backoffice host's certificates and keys are required the same way, and none is ever printed.
The entrypoint decodes each into a `mktemp` file (umask 077), refuses one that is not a PEM certificate or a PEM
private key, hands Pkl the four **paths**, checks after the render that each certificate names its host
(`KINETIX_BACKOFFICE_ONION_HOST`, and `KINETIX_BACKOFFICE_HOST` without its port; `openssl x509 -checkhost`, its
output swallowed), and removes the four files (a trap removes them on any refusal). Pkl reads the files itself
(`read("file:…")`) rather than taking the PEM as a property because a property is a command-line argument, and a
process's arguments are readable by every user of the host (`/proc/<pid>/cmdline`) while it runs; identity's public
key may travel that way, a private key may not. Pkl refuses a file without the PEM marker with a fixed message rather
than a type constraint, because a violated constraint prints the value. Kong refuses at start a key that is not the
certificate's (`certificate does not match key`), without printing either. A changed onion address or backoffice host
with a certificate not yet re-issued is therefore a gateway that does not start, not one browsers refuse.

## Admin-only routes answer only the staff network

Hardening item 3, option (a), ruled 2026-10-22. Each admin-only path has a dedicated route carrying Kong's
`ip-restriction` plugin (`staffGate` in the Pkl) with `allow` = `KINETIX_GATEWAY_STAFF_RANGES`:

| Route | Paths | Service |
| :--- | :--- | :--- |
| `identity-staff-route` | `/api/v1/sellers/applications`, `/api/v1/couriers/applications`, `~/api/v1/sellers/[^/]+/(verify\|reject)`, `~/api/v1/couriers/[^/]+/(approve\|reject)` | `identity-service` (with `jwt`) |
| `catalog-categories-staff-route` | `/api/v1/categories` for `POST`, `PUT`, `PATCH`, `DELETE` | `catalog-categories` |
| `warehouse-bins-staff-route`, `-stock-receipts-`, `-stock-adjustments-` | `/api/v1/warehouse/{bins,stock_receipts,stock_adjustments}` | `warehouse-bins`, `warehouse-stock-receipts`, `warehouse-stock-adjustments` |
| `matching-drivers-staff-route`, `matching-backoffice-staff-route` | `/api/v1/matching/drivers`, `/api/v1/matching/backoffice` | `matching-drivers`, `matching-backoffice` (with `jwt`) |
| `order-staff-route` | `~/api/v1/orders/(?i)search`, `~/api/v1/orders/(?i)sagas`, `~/api/v1/orders/(?i)returns/needs-attention`, `~/api/v1/orders/(?i)returns/[^/]+/reject`, `~/api/v1/orders/[^/]+/(?i)complete` | `order-service` |
| `seal-predicates-staff-route` | `/api/v1/seal/predicates` for `POST`, `DELETE` | `seal-service` (with `jwt`) |

Each staff route keeps what the route it was split from had: the same upstream host and resulting path, the same
`strip_path`, the same route plugins (`jwt` on identity, matching and seal), the per-route `rate-limiting` (and `cors` when
origins are configured) that every TLS route carries, and the global `correlation-id` and `prometheus` plugins. `PATCH` on categories is fenced although catalog serves none, so a
future one is admin-only from its first day. Mixed endpoints, which a user or an admin may call
(`GET /api/v1/users/{id}/profile`, `GET /api/v1/sellers/{id}/application`, `GET /api/v1/orders/{orderId}`,
pricing's creates), are not fenced: a network cannot tell the two callers apart. They rely on identity's attempt
limits and admin two-factor, and on the admin audit.

**Why each route wins.** Kong 3.9's `traditional_compatible` router ranks a route with `methods` above one
without, then a regex path above a prefix, then a longer prefix above a shorter one. Catalog's staff route
shares the public route's path and wins by its methods, so `GET` still goes to the public route. Seal's two
predicate routes share one path and list disjoint methods (`GET` and `OPTIONS` public, `POST` and `DELETE`
gated), so neither outranks the other: a method picks its route. Identity's and
order's staff routes win by a longer prefix or a regex inside their own services. Warehouse's and matching's
public routes strip `/api/v1/warehouse` and `/api/v1/matching`, and Kong strips the whole matched prefix, so a
staff route there needs its own service whose URL ends in the fenced segment (`…:3000/api/v1/bins`): the
upstream path is then the one the public route produced. One difference remains: Kong's ATC router always uses
`path_handling` v0 (v1 is not available in it), which puts a slash before a suffix glued to the fenced segment,
so `/api/v1/warehouse/bins.json` reaches warehouse as `/api/v1/bins/.json` (404) rather than
`/api/v1/bins.json`. The gate is never weaker for it. These routes report under their own service names in
Prometheus.

**Spellings.** Kong normalises the path before matching and forwards the normalised path (merged `//`,
resolved `.` and `..`, decoded percent-encoded unreserved characters), so `/api/v1/warehouse//bins` and
`/api/v1/warehouse/%62ins` are fenced and reach warehouse as `/api/v1/bins`. Identity (Fastify), catalog
(Django), warehouse (Rails) and matching (Phoenix) route case-sensitively, so a prefix covers every spelling
they serve. Order runs ASP.NET Core, whose routing ignores case, so `/api/v1/orders/x/COMPLETE` completes an
order: order's staff paths are regexes with `(?i)` after `/api/v1/orders/`, the part `order-route` itself
matches case-sensitively. Regex paths are anchored at the start and open at the end, so a trailing slash or a
longer tail is fenced too.

**The answer.** A refused address gets Kong's `403` with `{"message":"This route is not available from your
network","request_id":"…"}`. The message is fixed because Kong's default names the caller's address. `jwt`
(priority 1450) runs before `ip-restriction` (990) and Kong OSS cannot reorder plugins, so on identity's,
matching's and seal's staff routes a request without a valid token gets `jwt`'s 401 first and one with a valid token gets
the 403. A CORS preflight is answered by `cors` (2000) before the gate; it carries no credentials and reveals
nothing. The refusal happens before `rate-limiting` (910), so refused requests are not counted.

**Adding an admin-only path** takes three changes: a path on a staff route here (methods only where the path
also serves public methods), a line in the admin table of `test/edge_probe/checks.sh`, and, in the lab, a line in
section 5 of `test/route_conformance.sh` if the route needs no token. The route goes inside `...api(...)` like
every other API route, which gives it its internal twin (below).

## How staff reach the admin-only routes

Over WireGuard, to the server's tunnel address, with the public host name, so that TLS verifies and the `Host`
header is the API's:

```sh
curl --resolve api.wildanfrananda.my.id:443:<the server's tunnel address> \
  -H "Authorization: Bearer $ADMIN_TOKEN" \
  https://api.wildanfrananda.my.id/api/v1/sellers/applications
```

A browser does the same with a hosts-file line mapping the API host to the tunnel address while the tunnel is
up. The tunnel addresses and the staff range are in `kinetix-infrastructure`.

Why Kong sees the tunnel address: the gateway's port is published by Docker, and a packet that arrives on the
WireGuard interface for that port is DNAT-ed to the container by Docker's iptables rule with its source address
kept (Docker masquerades only traffic leaving the containers' bridge). Kong has no `trusted_ips`, so
`$remote_addr`, which `ip-restriction` reads, is that TCP source: the staff peer's tunnel address. The same
request over the internet carries the client's public address and is refused.

**This is proved on Docker networks, not on the server.** `test/edge_probe.sh` proves Kong's behaviour with real
source addresses; the server's path (WireGuard → Docker DNAT → Kong) is the user's to prove after the release: an
admin call over the tunnel reaches its service, the same call over mobile data gets the 403, and the access log
shows the tunnel address for the first. Three things change the source address Kong sees: a connection from the
server to itself (Docker's userland proxy answers it from the bridge gateway, so it is refused), a Docker or
firewall change that masquerades inbound traffic, and a proxy in front of the API host (next section).

In the lab, a connection from the Mac to the published port reaches Kong from the gateway address of the
network the gateway container is on (measured 2026-10-23 on Docker Desktop: a curl to `127.0.0.1:<published
port>` was logged from `10.231.30.1`, the gateway of that container's network). The lab's range must hold that
address for the Mac to act as staff, which is stable only if the compose network's subnet is pinned; containers
on the network have their own addresses and stay outside it unless the range is the whole subnet.

## Behind a proxy (hardening item 5): the switch, not yet applied

Kong is the edge today and trusts no forwarded header. When the API host moves behind a proxy (Cloudflare, say),
apply all of this together with the DNS switch:

1. Gateway environment in `compose.prod.yaml`:
   `KONG_TRUSTED_IPS=<every range the proxy publishes, comma-separated>` (Cloudflare:
   `https://www.cloudflare.com/ips-v4` and `/ips-v6`), `KONG_REAL_IP_HEADER=CF-Connecting-IP` (one address,
   set by the proxy), and `KONG_REAL_IP_RECURSIVE=on` (needed only if the header is `X-Forwarded-For`, where it
   makes nginx take the right-most address that is not trusted). Never put the staff range, a private range or
   `0.0.0.0/0` in `trusted_ips`: any peer in it may name its own address.
2. What it does: nginx's realip module replaces `$remote_addr` with the header's address only when the TCP peer
   is in `trusted_ips`. `ip-restriction` and `rate-limiting` (`limit_by = "ip"` reads
   `kong.client.get_forwarded_ip()`, i.e. `$remote_addr`) then see the real client. Without it every client
   behind the proxy shares the proxy's few addresses: the per-address limits (100 a minute, 600 on Midtrans'
   route) become shared by everyone, and the staff gate sees only the proxy. Staff keep reaching the gate over
   WireGuard, which bypasses the proxy; through the proxy they are refused, as they should be.
3. What reaches the services: `X-Real-IP` is `$remote_addr` (the real client after realip);
   `X-Forwarded-For` is the incoming header plus Kong's TCP peer (`$realip_remote_addr`, the proxy). identity's
   `trustProxy` (`src/infrastructure/http/gateway_hop.ts`) trusts only the gateway hop and takes the last
   `X-Forwarded-For` entry, which would then be the proxy: identity's per-address throttles would key on the
   proxy. identity must change in the same release (read `X-Real-IP` from the gateway hop, or trust the proxy's
   ranges at the next hop), and so must any other service that keys on the client address.
4. The origin accepts only the proxy on 443. Docker-published ports bypass ufw, so the filter goes in the
   `DOCKER-USER` chain (or the provider's firewall): on the public interface, `RETURN` for each proxy range with
   `-m conntrack --ctorigdstport 443`, then `DROP` for the rest of `--ctorigdstport 443`. WireGuard's interface
   stays open, or staff lose the gate.
5. Prove it: two clients behind the proxy have separate rate-limit budgets; a direct connection to the origin's
   public address is refused; the staff gate answers over WireGuard and refuses through the proxy; identity
   throttles per client.

## The browser apps' hosts: `/bff/` to the edge, nothing else (X14)

`EDGE-SERVICE.md` §10 in `kinetix-infrastructure` is the design. On `KINETIX_BACKOFFICE_HOST` and
`KINETIX_SELLER_HOST`, `edge-backoffice-route` and `edge-seller-route` send `/bff/` and everything under it to
`http://kinetix-edge-service:8080`, path and `Host` unchanged (`strip_path = false`, `preserve_host = true`:
the edge picks the app by host). Both carry the per-address rate limit; the backoffice one also carries the
staff gate, the same plugin and 403 body as the admin-only routes. Neither carries `jwt` (the edge holds the
session and sends identity's token on) or `cors` (the app and the edge share an origin).

- **`/bff/`, not `/bff`.** Kong's prefixes are string prefixes, so `/bff` would also send `/bffx` to the edge.
  Every path §10 lists is under `/bff/`; `/bff` itself answers 404.
- **Kong gets the host without its port.** The variables keep `host:port` in the lab because the edge builds
  the app's origin from them, but a route host with a port matches only that port. Without it the routes
  match the name whatever port the `Host` header names, so `backoffice.localhost:9999` cannot reach an API
  route either.
- **Everything else on those hosts is the app or a 404, never the API.** The API routes name no host, so without
  more they answer on any host, and an API answer under the app's origin is content on the origin that holds the
  session cookie. `backoffice-app-route` (since 2026-10-27, infra `docs/BACKOFFICE.md` BO-D3) takes `/` on the
  backoffice host and sends it to `http://kinetix-backoffice:8080`, the backoffice's static app, behind the staff
  gate and its own per-address limit (Kong keys the counter by route, so assets never spend `/bff/`'s budget);
  path unchanged, `Host` not kept. Its `/tiles/`, the map's archive, has a route of its own (below, "The backoffice's
  map tiles"). `seller-unrouted-route` takes `/` on the seller host and answers
  `404 {"message":"Not found"}` with `request-termination` until the seller web exists. Until the backoffice
  container runs, the staff network gets Kong's `503` for a name that does not resolve there. Both win because Kong 3.9's priority puts the
  number of matching fields first and then a plain (non-wildcard) host: host + path beats every host-less
  route, which has at most two fields (methods + path), and the `/bff/` route beats its catch-all by the
  longer prefix. A host-less route with three fields (methods, headers and path) would outrank the
  catch-all; the probe's table of paths on those hosts would show it. Neither catch-all carries methods, on
  purpose: a method it did not list would fall through to the API routes. The app answers a method it does not
  serve itself. Kong does not lowercase the
  `Host` header before routing, so `BACKOFFICE.…` matches neither route and reaches the API like any other
  host; browsers always send the lowercase name, so no page can be served that way.

**`rate-limiting` and `cors` are route plugins now, not global.** Kong OSS cannot exclude a route from a
global plugin (a route's own copy with `enabled = false` is skipped, and the global one runs), and the twins
must carry no rate limit while `/bff/` must carry no CORS. `onPublicListener` adds both to every TLS route
(no `cors` on the five browser-app routes, and no second limit where a route has its own, as Midtrans' and the
backoffice's `/tiles/` do).
A cost: Kong's limit counter is keyed by the plugin's route, so the per-address budget of 100 a minute is now
per route, where the global plugin shared one budget across the API. Only `correlation-id` and `prometheus`
remain global.

## The internal listener and the twins

The edge calls the API through the gateway (§10, "The gateway's internal listener"), at
`http://kinetix-api-gateway:8000`. `KONG_PROXY_LISTEN` is `0.0.0.0:8443 ssl, 0.0.0.0:8000, 0.0.0.0:8081, 0.0.0.0:8444 ssl`:
8000 is plaintext and must never be published (8081 and 8444 are the onion listeners, below). The `kong` base image
already declares `EXPOSE 8000` (with 8001, 8443 and 8444), which a Dockerfile cannot undo, so `docker run -P` would
publish 8000 and 8444: publish ports explicitly, as infra's compose does (8443 only). Every API route is written once, inside `...api(...)`, and Pkl renders it twice:
the route the TLS listener serves (`protocols = ["https"]`, with its staff gate, rate limit and `cors`), and
its twin `<name>-internal` (same paths, methods, service, `strip_path` and `jwt`; no `ip-restriction`, no
`rate-limiting`, no `cors`). `/health`, `security.txt`, the courier socket, storage and the browser-app routes
have no twin (`publicOnly`, `browserApp`); the merchant socket has one (below).

**Why `protocols` alone would not do.** Kong 3.9 does not match on `protocols` for HTTP routes: the
`traditional_compatible` router never puts `net.protocol` in a route's expression, and after matching it
answers 426 only when an https-only route was matched over plaintext. A twin with `protocols = ["http"]`
and the original's paths would therefore tie with the original on the TLS listener, and whichever Kong
ordered first would win, for staff routes as well (measured 2026-10-23 with the probe: rendered that way, an
outside address reached `POST /api/v1/warehouse/bins` over TLS, and most twins never served the plaintext
listener). So each twin also names `hosts = ["kinetix-api-gateway"]`,
which raises it above its original (one more matching field) only when the request names that host, and
starts with `pre-function` code that answers `421 {"message":"Misdirected Request"}` unless the request
arrived in plaintext on port 8000 (`kong.request.get_scheme()` and `get_port()` read the connection, not a
header). A TLS request that names `kinetix-api-gateway` matches the twin and is refused before `jwt`; one
that does not matches the TLS route. A plaintext request that does not name the host matches only TLS
routes and gets Kong's 426. The `Host` header alone cannot bind a twin to the listener: Kong takes the port
for `host:port` matching from the `Host` header when it has one.

What the edge must do: call `http://kinetix-api-gateway:8000/api/...` with that `Host` (the default for that
URL; a `Host` copied from the browser matches no twin and gets 426).

**Why the twins carry no staff gate and no rate limit.** Their TCP peer is always the edge. The gate would
see the edge's address, never the staff member's, so it would refuse every admin from the backoffice (or
admit everyone, if the edge's network were in the range). The per-address limit would put every web user in
one budget. The browser's own address is checked where the browser enters: the staff gate and the rate
limit on `/bff/`. The services' own role checks still apply to every call.

**What someone on the network could do, and what not.** The listener is reachable only from containers on
the `kinetix` network. A container there could call an admin-only path through a twin from an address
outside the staff range, and without a rate limit, but it still needs a token identity issued (`jwt` on the
twin where the route has it, and each service's role check): with a stolen admin token it acts as that
admin. Paths without `jwt` at the gateway (catalog, warehouse, order, pricing, review, Midtrans, the merchant
socket) are as open to it as they are on the TLS listener, minus the per-address limit. From outside the network the listener is
unreachable, and a TLS request naming `kinetix-api-gateway` gets the 421. The guard passes only plaintext that
arrived on port 8000, so publishing 8000 is the one change that would put the twins on the internet.

**What the upstream sees.** Kong trusts no forwarded header, so the edge's `X-Forwarded-For` arrives intact
with the edge's address appended (`<browser>, <edge>`), `X-Real-IP` is the edge, `X-Forwarded-Host` is
`kinetix-api-gateway` and `X-Forwarded-Port` is 8000. `X-Forwarded-Proto` is `https`: the guard sets it,
because Kong would report its own plaintext hop and matching's production endpoint (`force_ssl` with
`rewrite_on: [:x_forwarded_proto]`) would redirect every call; every request the edge makes started as a
browser's TLS request to `/bff/`. A service that keys on the last `X-Forwarded-For` entry (identity's
`trustProxy`) sees the edge, which is why the edge calls identity directly for sign-in. `X-Request-Id` from
the edge is kept (`correlation-id` only fills a missing one).

**The merchant socket's twin (2026-10-27).** The edge proxies the seller web's WebSocket (X21) to
`/ws/v1/matching/merchant` and `/ws/v1/matching/merchant/websocket` on this listener, so
`matching-merchant-socket-route` is written inside `...api(...)` and gets `matching-merchant-socket-route-internal`:
the same two paths, `strip_path` and service, no `jwt` (matching checks the token and the seller role), the
guard first, no gate, limit or `cors`. Kong OSS passes an upgrade through any `http` or `https` route, so the
twin needs nothing the API twins lack; the probe shows `Upgrade`, the query and `X-Forwarded-Proto: https`
reaching the upstream. The courier socket keeps no twin: couriers use the app, which dials the TLS listener.
The public socket routes are unchanged.

**90-second timeouts on two services (2026-10-27).** The edge holds the seller web's merchant socket with 90 s
idle timeouts, and Kong's default `read_timeout` and `write_timeout` (60 s) would close an idle socket first.
`edge-service` (the `/bff/` routes on both app hosts) and `matching-merchant-socket` (the public route and its
twin) set both to 90000 ms (`idleSocketTimeout`); `connect_timeout` and every other service keep Kong's
defaults, and the invariants refuse any other value. A slow `/bff/` call or a silent merchant socket therefore
waits up to 90 s for Kong's 504 or close, on the public merchant socket too.

## The onion listeners (2026-10-28; HTTPS since 2026-10-30)

Infra `docs/BACKOFFICE.md` §10 (BO-D8 to BO-D10) is the design: the backoffice leaves the public internet and
is reached as a Tor v3 onion service with client authorization, with the WireGuard tunnel as the fallback. Infra
`docs/BACKOFFICE-ONION-TLS.md` adds TLS on top, from a certificate authority of our own. The `tor` container
forwards the onion's port 443 to `kinetix-api-gateway:8444` (TLS, Kong's `0.0.0.0:8444 ssl`) and its port 80 to
`kinetix-api-gateway:8081` (plaintext). `KONG_PROXY_LISTEN` is `0.0.0.0:8443 ssl, 0.0.0.0:8000, 0.0.0.0:8081,
0.0.0.0:8444 ssl` (the image's default, and infra's compose sets the same); 8081 and 8444, like 8000, are never
published.

**Why HTTPS, when Tor already encrypts.** It adds no secrecy: the address is the service's key and only clients
with a key can fetch its descriptor. It is for software that trusts only an `https://` origin: KeePassXC offers
passkeys only to `https://` (or localhost), and Chrome through Tor's SOCKS port treats `http://…onion` as
insecure, so it can neither use WebAuthn nor keep the `Secure` session cookie. Let's Encrypt issues nothing for
`.onion`, so the certificate comes from a CA name-constrained to the onion address, whose key stays on the laptop;
staff browsers import its certificate.

Three routes, all `hosts = [KINETIX_BACKOFFICE_ONION_HOST]`, `protocols = ["http", "https"]`, written by
`onOnionListener`:

| Route | Path | Service |
| :--- | :--- | :--- |
| `edge-backoffice-onion-route` | `/bff/` (`strip_path = false`, `preserve_host = true`) | `edge-service`, the same service and 90 s timeouts as the backoffice host's `/bff/` |
| `backoffice-app-onion-route` | `/` (`strip_path = false`, `Host` not kept) | `backoffice-app` |
| `backoffice-tiles-onion-route` | `/tiles/` (`strip_path = false`, `Host` not kept), 1200 a minute | `backoffice-app` (below, "The backoffice's map tiles") |

- **The guard.** Each starts with `pre-function` code (`onionListenerOnly`) with three answers. HTTPS that arrived
  on port 8444 is served. Plaintext that arrived on port 8081 gets `308` with `Location: https://<onion
  address><path and query>` and nothing is forwarded. Anything else gets `421 {"message":"Misdirected Request"}`.
  Kong 3.9 does not match on `protocols` (see the twins), so the guard is what binds the routes to their listeners:
  without it a TLS request naming the onion address on 8443, or a plaintext one on 8000, would reach the backoffice.
  The twins' guard pins 8000 the same way, so a twin never answers on 8081 or 8444. `protocols` lists both schemes
  only so that the guard runs at all: a plaintext request matching an https-only route gets Kong's 426 before any
  plugin.
- **The redirect.** `308`, not `301`, so a `POST` from a page loaded over the old plaintext origin is re-sent over
  HTTPS with its body instead of turning into a `GET`. The `Location` carries no port, because Tor maps the onion's
  443 to 8444. Its host is the configured onion address, not read from the request: the route matches only that
  host, so it is the request's host, and an absolute-form request line cannot steer the redirect elsewhere. The
  path and query are the request's own, unnormalised (`kong.request.get_path_with_query()`), so the browser asks
  HTTPS for exactly what it asked before. The guard runs before `rate-limiting`, so redirects are not counted. The
  body is nginx's stock `308 Permanent Redirect` page (`kong.response.exit` without a body), which names no engine.
- **The certificate.** A Kong `certificates` entity (fixed `id`, which decK requires) carries the leaf and its key
  with `snis = [<onion address>]`, so `KONG_SSL_CERT`, the public listener's certificate, is untouched. Kong picks a
  certificate by SNI on every TLS listener, so 8443 also presents the onion's certificate to a client that sends the
  onion address as SNI (and the guard then answers 421); a client on 8444 without SNI gets the default certificate.
  Tor Browser always sends SNI.
- **The admin API is off** (`KONG_ADMIN_LISTEN=off` in the image). Kong's default admin listener binds
  `127.0.0.1:8444`, and with it the proxy's `0.0.0.0:8444` fails at start (`bind() to 0.0.0.0:8444 failed (98:
  Address already in use)`, measured 2026-10-30). Nothing used the admin API: the config is rendered at start,
  `kong health` reads the processes, and metrics are on the status listener. An environment that sets
  `KONG_ADMIN_LISTEN` must keep it off 8444.
- **What the upstream sees.** On 8444 Kong reports its own TLS hop: `X-Forwarded-Proto: https`,
  `X-Forwarded-Port: 8444`. The edge picks the backoffice's onion face by its host and checks the browser's
  `Origin`, `https://<onion address>` (infra's `KINETIX_BACKOFFICE_ORIGINS`); identity's WebAuthn origin is the
  same. Passkeys made over the plaintext origin stay valid: their relying party is the host.
- **Why the onion routes win.** Host + path beats every host-less API route, as on the backoffice host, so
  `/api/...` on the onion address is the app's answer, never the API. On 8081 any other `Host` matches only TLS
  routes (Kong's 426) or a twin (its guard's 421), so plaintext serves nothing at all. On 8444 Kong cannot tell the
  listener from 8443, so a TLS request naming another host is served as on 8443: the API's public routes answer,
  every staff-gated route and the backoffice's TLS host refuse the `tor` container's address (403), a twin answers
  421. Reaching 8444 takes the `kinetix` network or Tor's client authorization, and nothing there is not already
  public on 8443.
- **No staff gate, and one rate-limit bucket.** Kong's TCP peer on 8081 and 8444 is always the `tor` container, so
  an address gate would see only it. Tor's client authorization is the gate: without the client key a browser
  cannot even fetch the onion service's descriptor. `perAddressLimit` stays on the edge's and the app's routes and
  `mapTileLimit` is on `/tiles/` (Kong keys each by route), but every onion visitor shares tor's address, so each is
  the face's whole budget for its route (100 a minute, 1200 for the map tiles), not a per-person one. The edge and
  identity see tor's address too, so identity's per-address sign-in throttle is one
  bucket for the onion face.
- **The onion address in logs.** Kong's access log carries no host. The address is in the rendered `kong.yml` inside
  the container (the routes' `hosts`, the guard's `Location` and the certificate's `snis`), and Pkl's duplicate-host
  refusal masks it.
- **Who can reach 8081 and 8444.** Any container on the `kinetix` network, as with 8000. Such a container already
  reaches `kinetix-edge-service:8080` and `kinetix-backoffice:8080` directly, so the listeners give it nothing new;
  the edge's own checks (the origin, an admin's sign-in with a second factor) still apply.
- **Renewal.** The leaf lives 397 days. Infra re-issues it from the laptop (`bin/kinetix onion tls <env>`) and
  redeploys the gateway at its live digest; nothing here changes.

`KINETIX_BACKOFFICE_HOST` keeps its staff-gated TLS routes: the WireGuard face, the fallback when Tor is down. Since
2026-11-09 it is a name with its own certificate (next section).

## The backoffice host's own certificate (2026-11-09)

Infra `docs/BACKOFFICE-TUNNEL-NAME.md` is the design. The WireGuard face was `https://<tunnel address>/`, and WebAuthn
refuses an IP address as a relying party (the relying party id must be a domain), so over the tunnel only the code
signed in, never a passkey. The face became a name: `backoffice.kinetix.internal` in production, mapped to the
tunnel address by one `/etc/hosts` line on each staff device; `backoffice.localhost:8443` in the lab. `.internal` is
reserved by ICANN for private use (2024), so nobody can register it, and it has no public DNS record.

- **The certificate.** A second Kong `certificates` entity (fixed `id` `4632fef8-a0d0-4d77-855f-baf3e859dbf8`)
  carries `KINETIX_BACKOFFICE_TLS_CERT_B64` and `_KEY_B64` with `snis = [<the backoffice host without its port>]`.
  The leaf comes from a second CA of our own, name-constrained to that host (infra `pki-prod/backoffice/`, the lab's
  `pki/backoffice/`), beside the onion's, which is untouched. A public CA cannot issue for `.internal`, and a public
  name would land in Certificate Transparency logs, while the backoffice has no public name (BO-D8 to BO-D10).
  `KONG_SSL_CERT`, the public listener's default, and the onion's entity are untouched; the API, seller and storage
  hosts still get the default. Kong picks a certificate by SNI on every TLS listener, so 8444 also presents this one
  to that SNI, where the backoffice routes refuse the `tor` container's address as before.
- **A name, never an address.** Pkl refuses a backoffice host that is an IPv4 address, with or without a port (an
  IPv6 address never matched the host pattern). TLS
  sends no address as SNI (RFC 6066 §3), so a certificate entity for one would never be chosen, and Kong refuses one
  at start anyway (`snis` `name: must not be an IP`, measured 2026-11-09): without the Pkl check an address would be
  a gateway that fails at start with Kong's words, not a render that names the reason. The host pattern accepts a
  `.internal` name (CI renders `backoffice.kinetix.internal` and finds it on its three routes and on the one SNI) and
  still refuses capitals, a scheme, `:443`, and a name used twice.
- **The routes are unchanged.** `edge-backoffice-route` (`/bff/` to the edge, `Host` kept) and
  `backoffice-app-route` (the rest to the app) keep `hosts = [<the backoffice host without its port>]`, the staff
  gate and the per-address limit; `backoffice-tiles-route` (`/tiles/`, below) has the same host and gate. The gate
  is unchanged too: it reads the staff peer's tunnel address, which a name
  for the server does not change.
- **Passkeys.** A passkey belongs to the host it was made on, so one made on the onion never signs in over
  WireGuard and the reverse. Identity holds a relying party per face and picks it from `X-Kinetix-Origin`, which the
  edge sends after checking the browser's `Origin`; the gateway passes `/bff/` through with `Host` kept and adds
  nothing.
- **Order.** The production value had been the tunnel address, which this gateway now refuses at render, and the two
  variables are required. The gateway is released after infra's commit B (`platform.env` names the host, the stores
  hold the certificate, compose passes both variables), as the design's order has it.
- **Renewal.** Infra re-issues the leaf from the laptop (`bin/kinetix backoffice tls <env>`) and redeploys the
  gateway at its live digest; nothing here changes.

## The backoffice's map tiles: `/tiles/` (2026-11-09)

Infra `docs/BACKOFFICE-F5.md` is the design. The fleet and dispatch screens draw a street map with MapLibre from one
PMTiles archive that the backoffice serves itself, same origin, from a read-only volume in its nginx: `GET
/tiles/basemap.pmtiles` by HTTP range requests, with an `ETag` and `Cache-Control: no-cache`, and `GET
/tiles/basemap.json`, the archive's manifest. Two routes take `/tiles/`, one on each face, to the app's own service
`backoffice-app` (`strip_path = false`, `Host` not kept, no `methods`, as the app routes):

| Route | Host | Plugins |
| :--- | :--- | :--- |
| `backoffice-tiles-route` | the backoffice host without its port, `https` | the staff gate, the same plugin as `backoffice-app-route`'s; `mapTileLimit` |
| `backoffice-tiles-onion-route` | the onion address, `http` and `https` | the onion routes' guard (served on 8444, `308` from 8081, `421` anywhere else); `mapTileLimit` |

- **Why a route of its own.** Kong keys a limit's counter by its route, so a route of its own is a budget of its own:
  panning the map never spends the app route's 100 a minute, and the app's pages and assets never spend the map's. On
  the onion every visitor is tor's one address, so the app route's 100 is the face's whole budget, and one zoom from the
  whole country to a street needs more than that alone (below).
- **`/tiles/`, not `/tiles`**, for the reason `/bff/` has its slash: Kong's prefixes are string prefixes. `/tiles`,
  `/TILES/…` and a `..` that leaves `/tiles/` (Kong matches and forwards the normalised path) are the app route's, at
  its 100. `/tiles/` beats its face's catch-all `/` by the longer prefix, and host + path beats every host-less API
  route, so `/tiles/` on the API host is Kong's 404 and on the seller host the seller's 404.
- **`onOnionListener` keeps a route's own limit**, as `onPublicListener` does: the guard first, then the route's
  plugins, then `perAddressLimit` only when the route brings no `rate-limiting`. The two older onion routes render
  exactly as before.
- **1200 a minute (`mapTileLimit`), and why.** PMTiles over HTTP costs one range request per tile, a leaf directory now
  and then (the `pmtiles` client keeps a hundred), and when the map opens one 16 KiB read of the header and root
  directory and one of the metadata. MapLibre draws Protomaps' vector tiles at 512 px and needs, at each zoom, every
  tile the view overlaps: 9 on average (12 at most) for a 1280×800 map, 15 (20) for a full-HD one, 23 (24) at
  2560×1440, computed over random positions of the view on the tile grid. A pan by one view's width therefore fetches
  6 to 19 new tiles, a zoom step a whole new view, and a flight from the whole of Indonesia (z5) to a street (z15)
  eleven views, about 100 to 250 requests in a second or two. An admin's hard minute on a full-HD map, three such
  flights, twenty pans and twenty zoom steps, is about 500 + 240 + 300 ≈ 1050 requests. Over Tor a browser goes
  slower than that: Kong serves 8444 over HTTP/1.1 only (the listener has no `http2` flag: a client offering `h2` gets
  `http/1.1` by ALPN, on 8444 and on 8443, measured 2026-11-09), a browser opens six connections to a host, and an
  onion round trip takes about half a second to a second, so one Tor client sends at most about 6 to 12 requests a
  second, 360 to 720 a minute. 1200 holds one admin's hardest minute on the WireGuard
  face, where each staff address has its own bucket, and two admins at once on the onion, where they share one, short
  of both panning without pause. A refused tile is blank until the map asks for it again, and a 429 costs no data. A
  higher number buys nothing a person does; it only lets a runaway loop pull more of the archive through tor before
  the minute ends.
- **Range and conditional requests pass through untouched.** Kong proxies `Range`, `If-Range` and `If-None-Match` as
  the browser sent them and relays the backoffice's `206`, `304`, `Content-Range`, `ETag` and `Cache-Control` as nginx
  sent them: nginx's own range and not-modified filters do nothing to a proxied response (no proxy cache,
  `proxy_force_ranges` off), and Kong turns on no gzip, so the archive's strong `ETag` stays strong. Both matter to
  PMTiles: its client refuses a whole-file `200` to a range request, and compares each response's `ETag` with the first
  one's to notice that `basemap fetch` replaced the archive. Measured with the probe against the pinned Kong 3.9: a
  range comes back `206` with the app's `Content-Range` and exactly its bytes, `If-None-Match` with the archive's `ETag`
  gets the app's `304`, `If-Range` gets `206` with that `ETag` and the whole archive (`200`, `Accept-Ranges: bytes`)
  with another, the `ETag` is the one the app sent, and no `Content-Encoding` appears although the request offered
  gzip, deflate and br.
- **The probe's material belongs to the runner.** `material.sh` runs with `--user "$(id -u):$(id -g)"`. It ran as the
  container's root until 2026-11-10, and on GitHub's Linux runner the `app/tiles/` directory it made was root's, so the
  probe's own cleanup could not remove the archive (`rm: cannot remove …: Permission denied`) and the job failed after
  every probe group had passed. Docker Desktop maps ownership to the Mac's user, so it never showed on the laptop.
- **How the probe stands up the app.** The echo upstream (the same image, Kong) routes `/tiles/` to a static nginx
  server inside it (`test/edge_probe/tiles.conf`, through `KONG_NGINX_HTTP_INCLUDE`), keeping the `Host` the gateway
  sent. It serves a 96 KiB archive and a manifest made at test time, answers ranges and conditionals as the backoffice's
  nginx does, and echoes in `X-Echo-*` response headers the `Host`, `Range`, `If-None-Match` and `If-Range` it received
  and the `ETag` it sent.

## `/health` and `/.well-known/security.txt`

`/health` answers `{"status":"ok"}` and nothing else (hardening item 6: it named the engine). Both routes are
`request-termination` on `health-service`, whose URL is never contacted; CI's "no upstream outside the network"
check exempts that one URL.

`security.txt` (RFC 9116) is `text/plain; charset=utf-8`, five lines and a trailing newline. Its values mirror
`kinetix-docs/src/site/security_contact.ts` (report URL, `Expires`, languages, policy path) and `Canonical` is
`https://<KINETIX_PUBLIC_API_HOST>/.well-known/security.txt`. `Expires` is 2027-10-21T00:00:00.000Z: renew it
here and in `security_contact.ts` together, at least 30 days before (by 2027-09-21).

## The Phoenix client appends `/websocket`

phoenix.js connects `new Socket("/ws/v1/matching/driver")` to `/ws/v1/matching/driver/websocket`. Each socket
route therefore takes both its bare path (the installed courier app) and `<path>/websocket`, and both reach
matching's `/driver/websocket` or `/merchant/websocket`, the only two socket paths matching serves; the longer
path is stripped whole, so nothing is appended. The query (`vsn`, `token`) passes through. Long polling is not
routed. The merchant socket's internal twin takes the same two paths.

## Kong reads a token from `Authorization` only (2026-10-27)

Kong's `jwt` plugin looks for a token in the query (`uri_param_names`, default `["jwt"]`), in cookies
(`cookie_names`, default none) and in headers (`header_names`, default `authorization`). With the default,
`…?jwt=<token>` passed Kong, and a token in a URL lands in logs, history and `Referer`. `jwtPlugin` sets both
lists to `[]` (an empty set is valid in Kong 3.9.4's `kong/plugins/jwt/schema.lua`), so every `jwt` route and
its twin read only `Authorization: Bearer …`. A token anywhere else is a missing token: Kong's `401
{"message":"Unauthorized"}` with a bare `WWW-Authenticate: Bearer`, before the request leaves the gateway. The
sockets carry no `jwt` plugin (matching reads its own `?token=`), so this does not touch them.

## Gates

- CI `config-valid` (GitHub and GitLab, paired): Pkl renders with and without origins and storage, refuses a
  contradiction, refuses a render without a staff range or with an everyone range, puts the gate on twelve routes (the ten above, the backoffice app and its `/tiles/`),
  `/health` and `security.txt` as above; refuses a render without any of the three browser-app hosts, with `:443`,
  with an onion address that is not one (a scheme, a port, capitals, a v2 length, a DNS name), or with a host
  name used twice (the onion address as the backoffice's TLS host included), or with an address as the backoffice
  host, and renders `backoffice.kinetix.internal` as the backoffice host on its three routes and its SNI; refuses a
  render without the onion's certificate or key, or the backoffice host's, or with each file in the other's place,
  and the refusal never prints the key;
  `test/config_invariants.jq` over a JSON render (only `correlation-id` and `prometheus`
  global; every `jwt` plugin with empty `uri_param_names` and `cookie_names`; every TLS route https-only with
  a rate limit; every twin plaintext-only on the internal host with the guard first and no gate, limit or
  `cors`; the twins exactly the API routes and the merchant socket, each with its original's paths, methods,
  strip, service and `jwt`; each twin's guard pinning port 8000; the five browser-app routes as above; exactly
  the three onion routes, `http` and `https` on the onion host with the guard and the limit as their only plugins,
  one guard shared by all three, serving port 8444 alone and answering plaintext on 8081 with `308` to
  `https://<onion address>` and no port, `/bff/` to the edge with `Host` kept and `/` and `/tiles/` to the app, and
  no other route naming the onion host; the backoffice host's `/tiles/` to the app behind the very staff gate of
  `backoffice-app-route`; `minute = 1200` (local, per address, fault-tolerant, nothing else) on the two `/tiles/`
  routes and on no other route, and 100 on every other browser-app and onion route; exactly
  two certificates, each a PEM certificate and private key with its own id, certificate and key, whose `snis` are
  the onion host alone and the backoffice host (no port) alone; `read_timeout` and `write_timeout` 90000 on
  the edge's and the merchant socket's services only, with no `connect_timeout` anywhere); `deck file
  validate`; no upstream outside the network.
- CI `build-image` (GitHub): the image builds (its build step asserts the same render rules, the three onion routes
  and the two `/tiles/` routes with their limit, which the entrypoint asserts again at start, exactly the onion's
  and the backoffice host's certificate entities, each certificate once, with their `snis` (the backoffice host
  rendered from `host:8443`, so the port is seen stripped), a refusal without either pair, and a refusal of an
  address as the backoffice host), then
  `test/edge_probe.sh <image>` runs the image against an echo upstream (the same image, `request-termination`
  with `echo`) on two Docker networks, one inside the staff range and one outside: every admin-only path reaches
  its upstream from inside and gets the 403 from outside (forged `X-Forwarded-For` and `X-Real-IP` included),
  every public path reaches the same upstream path from both, and `/health`, `security.txt`, the socket paths and a
  CORS preflight answer as above. It also runs the browser-app hosts (`/bff/` reaches the edge's port with
  `Host` kept, the limit and no CORS; the backoffice's refuses an outside address; twenty-odd other paths answer
  404 on the seller host and reach `kinetix-backoffice:8080` on the backoffice host, or its 403 from outside), TLS requests naming the internal host or the onion address (421), and, from a third network outside the staff range, the
  plaintext listener: every API path through its twin, every `jwt` twin 401 without a token, the excluded
  routes 426, `X-Forwarded-For` intact, a burst of 120 unlimited. On every `jwt` route and twin, a valid token
  only in `?jwt=` or in a `jwt` cookie gets the 401 for a missing token. The merchant socket's twin passes an
  upgrade with its query and `X-Forwarded-Proto: https`; the same path answers 421 over TLS naming the internal
  host and 426 in plaintext naming any other, and the courier socket 426 in plaintext. The onion listeners, from
  that network, with a test CA name-constrained to the probe's onion address and a leaf it signed, both made at
  test time: HTTPS on 8444 with the onion address as SNI verifies against that CA; `/bff/` reaches the edge with
  the onion `Host` kept, `X-Forwarded-Proto: https`, the limit, no CORS and no gate; every other path (API paths,
  `..` spellings and `/bff` without its slash included) reaches the app; the address in capitals reaches neither;
  plaintext on 8081 for the onion address gets `308` to `https://<onion address><path and query>` (the raw path,
  the query, a `POST`, a `Host` with a port) with no rate limit and nothing forwarded; on 8081 the API, backoffice
  and seller hosts get 426 and the internal host 421; the onion address gets 421 on 8000 and over TLS on 8443 (SNI
  included); on 8444 the internal host gets 421, a public API path is served as on 8443, and admin and backoffice
  paths refuse the address. The backoffice host, with a test CA name-constrained to the probe's backoffice host and a
  leaf it signed (the probe's public certificate no longer names that host, as production's does not): HTTPS on 8443
  and on 8444 with that SNI verifies against that CA and against neither the public certificate nor the onion CA, and
  the API host still gets the public certificate; the backoffice's routes keep their gate on both listeners. The map
  tiles on both backoffice faces (the backoffice host from the staff network, the onion on 8444): two ranges come
  back `206` from the app with its `Content-Range` and bytes, its `ETag` and `Cache-Control` untouched and no
  `Content-Encoding`, `If-None-Match` gets its `304`, `If-Range` its `206` or the whole archive, the manifest its
  `200`, all under the limit 1200, and a burst of 150 ranges from one address is all `206` while the app route still
  answers under its 100; `/tiles`, `/TILES/…` and two `..` spellings are the app route's at 100; from outside the
  staff range the backoffice host's `/tiles/` gets the 403 (forged headers included), the seller host's the 404, the
  API host's Kong's 404; plaintext on 8000 and 8081 gets 426 for the browser-app hosts' `/tiles/`, 8081 redirects
  the onion's, and 8000 and 8443 answer 421 for it. The entrypoint refuses to start without the onion address or
  with one that is not one, with an address as the
  backoffice host, without the onion's or the backoffice host's certificate or key, with either in the other's place
  or not base64, with a certificate for other hosts (the public one, or the onion's on the backoffice host), with a
  backoffice host its certificate does not name, and with a key that is not the certificate's (Kong's own refusal),
  never printing any of them; once started it has left no temporaries in `/tmp`. Kong's own metrics then show that
  no twin and no onion route served a request on 8443, that every twin served a plaintext one, that all three onion
  routes answered 200 (8444) and 308 (8081), and that the onion's `/tiles/` answered 206 and 304. Curl refuses to
  resolve `.onion` names (RFC 7686) even with
  `--resolve`, so the probe's requests use `--connect-to`, which keeps the URL's host for SNI and `Host`. GitLab's
  image job comes from `kinetix-infrastructure`'s template and does not run the probe.
- The lab: `test/route_conformance.sh` against the running compose lab; section 5 checks that every admin-only
  route gives the same answer to the calling address and that no public route is gated. Run it from an address in
  the lab's range and from one outside it. Section 6 reads the backoffice host's CA at
  `kinetix-infrastructure/pki/backoffice/ca.crt` (or `BACKOFFICE_CA_FILE`): the backoffice host's certificate verifies
  against it and not against the gateway CA, and its routes are reached with it; its `/tiles/basemap.pmtiles` answers
  a range through the `/tiles/` route (limit 1200) with a PMTiles archive's first 16 KiB, `Content-Range` and `ETag`,
  and `If-None-Match` with `304`, and its `/` keeps the app's 100 (a missing archive, or the app's page in its place
  while the backoffice has no `/tiles/` yet, is a failure that says which). Section 7 also upgrades both sockets
  in plaintext (the merchant one reaches matching, the courier one gets 426); section 8 checks that a token in the
  query or a cookie is not read; section 9 checks the onion listeners from the lab network (8081 and 8444
  unpublished; 8444's certificate for the onion address verifies against `kinetix-infrastructure/pki/onion/ca.crt`, or
  `ONION_CA_FILE`; the app, the edge and the map tiles over HTTPS on 8444, the tiles as on the backoffice host; 308
  from 8081, `/tiles/` included; 421 for that address on 8000 and on 8443),
  without printing the address.
