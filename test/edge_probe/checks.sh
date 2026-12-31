#!/bin/sh
set -u

SIDE="$1"
GROUP="$2"
GATE_MESSAGE="This route is not available from your network"
TOKEN="$(cat /work/token)"
SCHEME=https
NAME="$API_HOST"
PORT=8443
CA=/work/tls.pem
ARCHIVE=/work/app/tiles/basemap.pmtiles
ARCHIVE_SIZE="$(wc -c < "$ARCHIVE" | tr -d ' ')"
MANIFEST=/work/app/tiles/basemap.json
TILE_LIMIT=1200
ASSET_LIMIT=1200
BACKOFFICE_BFF_LIMIT=600
SELLER_BFF_LIMIT=600
TILE_HOST=""
pass=0
fail=0

ok() {
  echo "  ok    $*"
  pass=$((pass + 1))
}

bad() {
  echo "  FAIL  $*"
  fail=$((fail + 1))
}

target() {
  SCHEME="$1"
  NAME="$2"
  PORT="$3"
  CA="${4:-/work/tls.pem}"
}

call() {
  method="$1"
  path="$2"
  auth="$3"
  shift 3
  if [ "$auth" = token ]; then
    set -- -H "Authorization: Bearer $TOKEN" "$@"
  fi

  : > /tmp/body
  status="$(curl -sS --path-as-is --max-time 10 \
    --cacert "$CA" \
    --connect-to "$NAME:$PORT:$GATEWAY_ADDRESS:$PORT" \
    -D /tmp/headers \
    -o /tmp/body \
    -w '%{http_code}' \
    -X "$method" \
    "$@" \
    "$SCHEME://$NAME:$PORT$path")"
}

header() {
  tr -d '\r' < /tmp/headers | grep -i "^$1:" | head -n 1 | cut -d' ' -f2-
}

message() {
  jq -r '.message // empty' /tmp/body 2>/dev/null
}

echoed() {
  jq -r '"\(.request.port) \(.request.method) \(.request.path)"' /tmp/body 2>/dev/null
}

listener_matches() {
  limit="$(header x-ratelimit-limit-minute)"
  if [ "$SCHEME" = https ]; then
    [ -n "$limit" ]
  else
    [ -z "$limit" ]
  fi
}

reaches() {
  call "$1" "$2" "$3"
  expected_port="$4"
  if [ "$SCHEME" = https ]; then
    case "$2" in
      /api/v1/auth|/api/v1/auth/*|/api/v1/couriers|/api/v1/couriers/*|/api/v1/orders|/api/v1/orders/*|/api/v1/cart|/api/v1/cart/*|/api/v1/payment|/api/v1/payment/*)
        expected_port=8080 ;;
    esac
  fi
  got="$(echoed)"
  got_host="$(jq -r '.request.headers.host // empty' /tmp/body 2>/dev/null)"
  case "$got_host" in
    kinetix-api-gateway|kinetix-api-gateway:*) host_ok=false ;;
    kinetix-*) host_ok=true ;;
    *) host_ok=false ;;
  esac
  if [ "$status" = 200 ] && [ "$got" = "$expected_port $1 $5" ] && [ "$host_ok" = true ] && listener_matches; then
    ok "$SCHEME $1 $2 -> :$expected_port $5 (host: $got_host, rate limit: ${limit:-none})"
  else
    bad "$SCHEME $1 $2 -> $status ${got:-$(head -c 200 /tmp/body)} host '$got_host' rate limit '${limit:-}' (wanted :$expected_port $1 $5)"
  fi
}

token_not_read_from_query_or_cookie() {
  call "$1" "$2?jwt=$TOKEN" none
  if [ "$status" = 401 ] \
    && [ "$(message)" = Unauthorized ] \
    && [ "$(header www-authenticate)" = Bearer ] \
    && [ "$(jq -r 'has("request")' /tmp/body 2>/dev/null)" = false ]; then
    ok "$SCHEME $1 $2?jwt=<valid token> -> 401 Unauthorized, Bearer: no token is read from the query"
  else
    bad "$SCHEME $1 $2?jwt=<valid token> -> $status $(head -c 200 /tmp/body) WWW-Authenticate '$(header www-authenticate)' (wanted jwt's 401 for a missing token)"
  fi

  call "$1" "$2" none -H "Cookie: jwt=$TOKEN"
  if [ "$status" = 401 ] && [ "$(message)" = Unauthorized ] && [ "$(header www-authenticate)" = Bearer ]; then
    ok "$SCHEME $1 $2 with the valid token in a jwt cookie -> 401 Unauthorized: no token is read from a cookie"
  else
    bad "$SCHEME $1 $2 with the valid token in a jwt cookie -> $status $(head -c 200 /tmp/body) (wanted jwt's 401 for a missing token)"
  fi
}

upgrade() {
  path="$1"
  shift
  call GET "$path?vsn=2.0.0&token=probe" none \
    --http1.1 \
    --max-time 3 \
    -H "Connection: Upgrade" \
    -H "Upgrade: websocket" \
    -H "Sec-WebSocket-Version: 13" \
    -H "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==" \
    "$@"
}

upgrade_reaches() {
  upgrade "$1"
  got="$(printf '%s|%s|%s|%s|%s|%s|%s' \
    "$(header x-echo-port)" \
    "$(header x-echo-path)" \
    "$(header x-echo-vsn)" \
    "$(header x-echo-upgrade)" \
    "$(header x-echo-forwarded-proto)" \
    "$(header upgrade)" \
    "$(header sec-websocket-accept)")"
  want="4000|$2|2.0.0|websocket|https|websocket|s3pPLMBiTxaQ9kYGzzhZRbK+xOo="
  if [ "$status" = 101 ] && [ "$got" = "$want" ] && listener_matches; then
    ok "$SCHEME upgrade $1 (Host $NAME) -> 101 from :4000 $2 with its query, Upgrade, the RFC 6455 accept key and X-Forwarded-Proto https (rate limit: ${limit:-none})"
  else
    bad "$SCHEME upgrade $1 (Host $NAME) -> $status '$got' rate limit '${limit:-}' (wanted 101 '$want')"
  fi
}

refused() {
  call "$@"
  if [ "$status" = 403 ] && [ "$(message)" = "$GATE_MESSAGE" ]; then
    ok "$1 $2 -> 403 from the staff gate"
  else
    bad "$1 $2 -> $status $(head -c 200 /tmp/body) (wanted the staff gate's 403)"
  fi
}

misdirected() {
  call "$@"
  misdirected_answer "$1" "$2"
}

misdirected_answer() {
  if [ "$status" = 421 ] \
    && [ "$(message)" = "Misdirected Request" ] \
    && [ "$(jq -r 'has("request")' /tmp/body 2>/dev/null)" = false ]; then
    ok "$SCHEME:$PORT $1 $2 naming ${3:-the internal host} -> 421 from its listener's guard, never proxied"
  else
    bad "$SCHEME:$PORT $1 $2 naming ${3:-the internal host} -> $status $(head -c 200 /tmp/body) (wanted 421)"
  fi
}

needs_tls() {
  call "$@"
  needs_tls_answer "$1" "$2"
}

needs_tls_answer() {
  if [ "$status" = 426 ] && [ "$(message)" = "Please use HTTPS protocol" ]; then
    ok "plaintext $1 $2 (Host $NAME) -> 426: only a TLS route matches, no twin"
  else
    bad "plaintext $1 $2 (Host $NAME) -> $status $(head -c 200 /tmp/body) (wanted 426)"
  fi
}

unrouted() {
  call "$@"
  if [ "$status" = 404 ] && [ "$(message)" = "Not found" ] && [ "$(jq -r 'has("request")' /tmp/body 2>/dev/null)" = false ]; then
    ok "$NAME $1 $2 -> 404, nothing but /bff/ is routed on this host"
  else
    bad "$NAME $1 $2 -> $status $(head -c 200 /tmp/body) (wanted the browser-app host's 404)"
  fi
}

reaches_app() {
  method="$1"
  path="$2"
  want_path="$(printf '%s' "$path" | sed -e 's#/[^/]*/\.\./#/#' -e 's#/[^/]*/%2e%2e/#/#')"
  expected_host="kinetix-backoffice:8080"
  expected_label="backoffice"
  if [ "$NAME" = "$SELLER_NAME" ]; then
    expected_host="kinetix-seller-web:8080"
    expected_label="seller"
  fi
  call "$@"
  got="$(jq -r '"\(.request.port) \(.request.headers.host) \(.request.path)"' /tmp/body 2>/dev/null)"
  if [ "$status" = 200 ] && [ "$got" = "8080 $expected_host $want_path" ]; then
    ok "$NAME $method $path -> the $expected_label app at $want_path"
  else
    bad "$NAME $method $path -> $status $(head -c 200 /tmp/body) (wanted the $expected_label app at $want_path)"
  fi
}

outside_bff() {
  host_app="$1"
  shift
  if [ "$host_app" = "$SELLER_NAME" ]; then
    reaches_app "$@"
  elif [ "$SIDE" = staff ]; then
    reaches_app "$@"
  else
    refused "$@"
  fi
}

reaches_edge() {
  method="$1"
  path="$2"
  shift 2
  call "$method" "$path" none "$@"
  got="$(jq -r '"\(.request.port) \(.request.method) \(.request.path) \(.request.headers.host)"' /tmp/body 2>/dev/null)"
  want="8080 $method $path $NAME:$PORT"
  want_limit=100
  if [ "$NAME" = "$BACKOFFICE_NAME" ]; then
    want_limit="$BACKOFFICE_BFF_LIMIT"
  elif [ "$NAME" = "$SELLER_NAME" ]; then
    want_limit="$SELLER_BFF_LIMIT"
  fi
  if [ "$status" = 200 ] \
    && [ "$got" = "$want" ] \
    && [ "$(header x-ratelimit-limit-minute)" = "$want_limit" ] \
    && [ -z "$(header access-control-allow-origin)" ]; then
    ok "$NAME $method $path -> the edge :8080 with Host $NAME:$PORT, limit $want_limit, no CORS"
  else
    bad "$NAME $method $path -> $status '$got' limit '$(header x-ratelimit-limit-minute)' acao '$(header access-control-allow-origin)' (wanted '$want' limit $want_limit)"
  fi
}

tile() {
  tile_path="$1"
  shift
  if [ -n "$TILE_HOST" ]; then
    set -- -H "Host: $TILE_HOST" "$@"
  fi

  call GET "$tile_path" none -H "Accept-Encoding: gzip, deflate, br" "$@"
}

from_the_app() {
  [ "$(header x-echo-host)" = "kinetix-backoffice:8080" ] && [ "$(header x-echo-port)" = 8080 ]
}

with_tile_limit() {
  [ "$(header x-ratelimit-limit-minute)" = "$TILE_LIMIT" ]
}

same_bytes() {
  if cmp -s "$1" /tmp/body; then
    echo same
  else
    echo differ
  fi
}

range_reaches_app() {
  first="$1"
  last="$2"
  tail -c +"$((first + 1))" "$ARCHIVE" | head -c "$((last - first + 1))" > /tmp/want
  tile /tiles/basemap.pmtiles -H "Range: bytes=$first-$last"
  if [ "$status" = 206 ] \
    && [ "$(header content-range)" = "bytes $first-$last/$ARCHIVE_SIZE" ] \
    && cmp -s /tmp/want /tmp/body \
    && [ "$(header x-echo-range)" = "bytes=$first-$last" ] \
    && [ -n "$(header etag)" ] \
    && [ "$(header etag)" = "$(header x-echo-etag)" ] \
    && [ "$(header cache-control)" = no-cache ] \
    && [ -z "$(header content-encoding)" ] \
    && from_the_app \
    && with_tile_limit; then
    ok "$NAME:$PORT Range bytes=$first-$last -> 206 from the app with its bytes, Content-Range and ETag untouched, the map-tile limit ($TILE_LIMIT)"
  else
    bad "$NAME:$PORT Range bytes=$first-$last -> $status Content-Range '$(header content-range)' bytes $(same_bytes /tmp/want) echoed Range '$(header x-echo-range)' ETag '$(header etag)' sent '$(header x-echo-etag)' Host '$(header x-echo-host)' port '$(header x-echo-port)' Cache-Control '$(header cache-control)' limit '$(header x-ratelimit-limit-minute)' encoding '$(header content-encoding)'"
  fi
}

conditionals_reach_app() {
  tile /tiles/basemap.pmtiles -H "Range: bytes=0-16383"
  etag="$(header etag)"

  tile /tiles/basemap.pmtiles -H "Range: bytes=0-16383" -H "If-None-Match: $etag"
  if [ "$status" = 304 ] \
    && [ -n "$etag" ] \
    && [ ! -s /tmp/body ] \
    && [ "$(header x-echo-if-none-match)" = "$etag" ] \
    && [ "$(header etag)" = "$etag" ] \
    && from_the_app \
    && with_tile_limit; then
    ok "$NAME:$PORT If-None-Match with the archive's ETag -> 304 from the app, which got the header as sent"
  else
    bad "$NAME:$PORT If-None-Match '$etag' -> $status echoed '$(header x-echo-if-none-match)' ETag '$(header etag)' Host '$(header x-echo-host)' (wanted the app's 304)"
  fi

  tile /tiles/basemap.pmtiles -H "Range: bytes=0-15" -H "If-Range: $etag"
  if [ "$status" = 206 ] \
    && [ "$(header content-range)" = "bytes 0-15/$ARCHIVE_SIZE" ] \
    && [ "$(header x-echo-if-range)" = "$etag" ] \
    && from_the_app; then
    ok "$NAME:$PORT If-Range with the archive's ETag -> 206 from the app"
  else
    bad "$NAME:$PORT If-Range '$etag' -> $status Content-Range '$(header content-range)' echoed '$(header x-echo-if-range)' (wanted the app's 206)"
  fi

  tile /tiles/basemap.pmtiles -H "Range: bytes=0-15" -H 'If-Range: "an-older-archive"'
  if [ "$status" = 200 ] \
    && [ -z "$(header content-range)" ] \
    && cmp -s "$ARCHIVE" /tmp/body \
    && [ "$(header accept-ranges)" = bytes ] \
    && [ "$(header x-echo-if-range)" = '"an-older-archive"' ] \
    && from_the_app; then
    ok "$NAME:$PORT If-Range with another ETag -> 200, the whole archive and Accept-Ranges: bytes from the app: the gateway answers no range itself"
  else
    bad "$NAME:$PORT If-Range with another ETag -> $status Content-Range '$(header content-range)' bytes $(same_bytes "$ARCHIVE") echoed '$(header x-echo-if-range)' (wanted the app's 200 with the whole archive)"
  fi
}

manifest_reaches_app() {
  tile /tiles/basemap.json
  if [ "$status" = 200 ] && cmp -s "$MANIFEST" /tmp/body && from_the_app && with_tile_limit; then
    ok "$NAME:$PORT /tiles/basemap.json -> 200 from the app, the map-tile limit"
  else
    bad "$NAME:$PORT /tiles/basemap.json -> $status bytes $(same_bytes "$MANIFEST") Host '$(header x-echo-host)' limit '$(header x-ratelimit-limit-minute)'"
  fi
}

app_route_not_tiles() {
  if [ -n "$TILE_HOST" ]; then
    reaches_app GET "$1" none -H "Host: $TILE_HOST"
  else
    reaches_app GET "$1" none
  fi

  if [ "$(header x-ratelimit-limit-minute)" = 100 ]; then
    ok "$NAME:$PORT GET $1 -> the app route's limit of 100, not the map tiles'"
  else
    bad "$NAME:$PORT GET $1 -> limit '$(header x-ratelimit-limit-minute)' (wanted the app route's 100)"
  fi
}

tile_burst() {
  limited=0
  attempt=0
  while [ "$attempt" -lt 150 ]; do
    tile /tiles/basemap.pmtiles -H "Range: bytes=$((attempt * 512))-$((attempt * 512 + 511))"
    [ "$status" = 206 ] || limited=$((limited + 1))
    attempt=$((attempt + 1))
  done

  if [ "$limited" -eq 0 ] && with_tile_limit; then
    ok "$NAME:$PORT 150 range requests in a burst from one address -> all 206 ($(header x-ratelimit-remaining-minute) of $TILE_LIMIT left this minute), past the app route's 100"
  else
    bad "$NAME:$PORT $limited of 150 range requests in a burst were not 206 (limit '$(header x-ratelimit-limit-minute)')"
  fi
}

static_asset_limit() {
  if [ -n "$TILE_HOST" ]; then
    reaches_app GET "$1" none -H "Host: $TILE_HOST"
  else
    reaches_app GET "$1" none
  fi

  if [ "$(header x-ratelimit-limit-minute)" = "$ASSET_LIMIT" ]; then
    ok "$NAME:$PORT GET $1 -> static asset limit of $ASSET_LIMIT"
  else
    bad "$NAME:$PORT GET $1 -> limit '$(header x-ratelimit-limit-minute)' (wanted static asset limit $ASSET_LIMIT)"
  fi
}

asset_burst() {
  limited=0
  attempt=0
  while [ "$attempt" -lt 150 ]; do
    if [ -n "$TILE_HOST" ]; then
      call GET /assets/index.js none -H "Host: $TILE_HOST"
    else
      call GET /assets/index.js none
    fi
    [ "$status" = 200 ] || limited=$((limited + 1))
    attempt=$((attempt + 1))
  done

  if [ "$limited" -eq 0 ] && [ "$(header x-ratelimit-limit-minute)" = "$ASSET_LIMIT" ]; then
    ok "$NAME:$PORT 150 static asset requests in a burst -> all 200 ($(header x-ratelimit-remaining-minute) of $ASSET_LIMIT left this minute), past the app route's 100"
  else
    bad "$NAME:$PORT $limited of 150 static asset requests in a burst were not 200 (limit '$(header x-ratelimit-limit-minute)')"
  fi
}

serves_tiles() {
  range_reaches_app 0 16383
  range_reaches_app 40000 40999
  conditionals_reach_app
  manifest_reaches_app
  for spelling in /tiles /TILES/basemap.pmtiles /tiles/../index.html /tiles/%2e%2e/index.html /assets /map /assets/../index.html; do
    app_route_not_tiles "$spelling"
  done

  static_asset_limit /assets/index.js
  static_asset_limit /map/style.json
  tile_burst
  asset_burst
  app_route_not_tiles /index.html
}

admin_table() {
  cat <<'ROUTES'
GET /api/v1/sellers/applications token 5000 /api/v1/sellers/applications
POST /api/v1/sellers/7/verify token 5000 /api/v1/sellers/7/verify
POST /api/v1/sellers/7/reject token 5000 /api/v1/sellers/7/reject
GET /api/v1/couriers/applications token 5000 /api/v1/couriers/applications
POST /api/v1/couriers/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e/approve token 5000 /api/v1/couriers/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e/approve
POST /api/v1/couriers/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e/reject token 5000 /api/v1/couriers/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e/reject
POST /api/v1/couriers/register/approve token 5000 /api/v1/couriers/register/approve
POST /api/v1/sellers//7/verify token 5000 /api/v1/sellers/7/verify
POST /api/v1/categories none 8000 /api/categories
POST /api/v1/categories/ none 8000 /api/categories/
PUT /api/v1/categories/3 none 8000 /api/categories/3
PUT /api/v1/categories/3/ none 8000 /api/categories/3/
PATCH /api/v1/categories/3 none 8000 /api/categories/3
DELETE /api/v1/categories/3 none 8000 /api/categories/3
POST /api/v1/warehouse/bins none 3000 /api/v1/bins
POST /api/v1/warehouse/bins/ none 3000 /api/v1/bins/
POST /api/v1/warehouse/stock_receipts none 3000 /api/v1/stock_receipts
POST /api/v1/warehouse/stock_adjustments none 3000 /api/v1/stock_adjustments
POST /api/v1/warehouse//bins none 3000 /api/v1/bins
POST /api/v1/warehouse/x/../bins none 3000 /api/v1/bins
POST /api/v1/warehouse/%62ins none 3000 /api/v1/bins
GET /api/v1/matching/drivers token 4000 /api/v1/drivers
GET /api/v1/matching/drivers/nearby token 4000 /api/v1/drivers/nearby
GET /api/v1/matching/drivers/42 token 4000 /api/v1/drivers/42
GET /api/v1/matching//drivers token 4000 /api/v1/drivers
GET /api/v1/matching/backoffice/dispatches token 4000 /api/v1/backoffice/dispatches
POST /api/v1/matching/backoffice/dispatches/9/assign token 4000 /api/v1/backoffice/dispatches/9/assign
GET /api/v1/orders/search token 8001 /api/v1/orders/search
GET /api/v1/orders/SEARCH token 8001 /api/v1/orders/SEARCH
GET /api/v1/orders/search/ token 8001 /api/v1/orders/search/
GET /api/v1/orders/search?status=PAID,DELIVERED&limit=50 token 8001 /api/v1/orders/search
GET /api/v1/orders//search token 8001 /api/v1/orders/search
GET /api/v1/orders/sagas/needs-attention token 8001 /api/v1/orders/sagas/needs-attention
GET /api/v1/orders/sagas/needs-attention/count token 8001 /api/v1/orders/sagas/needs-attention/count
GET /api/v1/orders/SAGAS/needs-attention token 8001 /api/v1/orders/SAGAS/needs-attention
GET /api/v1/orders/returns/needs-attention token 8001 /api/v1/orders/returns/needs-attention
POST /api/v1/orders/returns/RET-1/reject token 8001 /api/v1/orders/returns/RET-1/reject
POST /api/v1/orders/Returns/RET-1/Reject token 8001 /api/v1/orders/Returns/RET-1/Reject
POST /api/v1/orders/ORD-1/complete token 8001 /api/v1/orders/ORD-1/complete
POST /api/v1/orders/ORD-1/Complete token 8001 /api/v1/orders/ORD-1/Complete
POST /api/v1/seal/predicates token 8012 /api/v1/seal/predicates
DELETE /api/v1/seal/predicates/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e token 8012 /api/v1/seal/predicates/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e
GET /api/v1/seal/cases token 8012 /api/v1/seal/cases
GET /api/v1/seal/cases/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e token 8012 /api/v1/seal/cases/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e
GET /api/v1/quantum/budget token 8016 /api/v1/quantum/budget
GET /api/v1/quantum/backends/health token 8016 /api/v1/quantum/backends/health
GET /api/v1/quantum/jobs token 8016 /api/v1/quantum/jobs
POST /api/v1/quantum/jobs/quote token 8016 /api/v1/quantum/jobs/quote
POST /api/v1/quantum/jobs token 8016 /api/v1/quantum/jobs
ROUTES
}

public_table() {
  cat <<'ROUTES'
POST /api/v1/auth/login none 5000 /api/v1/auth/login
POST /api/v1/auth/2fa/passkey/options none 5000 /api/v1/auth/2fa/passkey/options
POST /api/v1/auth/2fa/passkey/verify none 5000 /api/v1/auth/2fa/passkey/verify
POST /api/v1/couriers/register none 5000 /api/v1/couriers/register
GET /.well-known/jwks.json none 5000 /.well-known/jwks.json
GET /api/v1/auth/me token 5000 /api/v1/auth/me
GET /api/v1/users/7/profile token 5000 /api/v1/users/7/profile
GET /api/v1/sellers/7/application token 5000 /api/v1/sellers/7/application
POST /api/v1/sellers/7/onboard token 5000 /api/v1/sellers/7/onboard
GET /api/v1/categories none 8000 /api/categories
GET /api/v1/categories/ none 8000 /api/categories/
GET /api/v1/categories/3 none 8000 /api/categories/3
GET /api/v1/products none 8000 /api/products
GET /api/v1/products/SKU-1 none 8000 /api/products/SKU-1
POST /api/v1/products/create/ none 8000 /api/products/create/
GET /api/v1/products/search none 8088 /api/v1/products/search
GET /api/v1/warehouse/fulfillment_tasks none 3000 /api/v1/fulfillment_tasks
GET /api/v1/warehouse/merchants/me none 3000 /api/v1/merchants/me
POST /api/v1/warehouse/returns/RET-1/received none 3000 /api/v1/returns/RET-1/received
GET /api/v1/matching/driver/me token 4000 /api/v1/driver/me
POST /api/v1/matching/merchant/orders token 4000 /api/v1/merchant/orders
POST /api/v1/matching/shipping/options token 4000 /api/v1/shipping/options
GET /api/v1/pricing/vouchers none 6000 /api/v1/vouchers
POST /api/v1/cart/items token 8001 /api/v1/cart/items
POST /api/v1/orders/checkout token 8001 /api/v1/orders/checkout
GET /api/v1/orders/my-orders token 8001 /api/v1/orders/my-orders
GET /api/v1/orders/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e token 8001 /api/v1/orders/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e
GET /api/v1/reviews/products/SKU-1 none 8002 /api/v1/reviews/products/SKU-1
POST /api/v1/payment/gateway/midtrans/notifications none 8003 /api/v1/payment/gateway/midtrans/notifications
GET /api/v1/payment/wallet/customer/balance token 8003 /api/v1/payment/wallet/customer/balance
GET /api/v1/proofs/liabilities/latest token 8010 /api/v1/proofs/liabilities/latest
GET /api/v1/proofs/registrations token 8010 /api/v1/proofs/registrations
POST /api/v1/seal/courier-credentials token 8012 /api/v1/seal/courier-credentials
GET /api/v1/seal/courier-credentials/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e token 8012 /api/v1/seal/courier-credentials/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e
GET /api/v1/seal/predicates none 8012 /api/v1/seal/predicates
GET /api/v1/seal/holder none 8012 /api/v1/seal/holder
GET /api/v1/seal/holder/0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e/holder.js none 8012 /api/v1/seal/holder/0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e/holder.js
GET /api/v1/seal/registry/snapshot none 8012 /api/v1/seal/registry/snapshot
GET /api/v1/seal/report-registry/snapshot none 8012 /api/v1/seal/report-registry/snapshot
POST /api/v1/seal/reporters token 8012 /api/v1/seal/reporters
GET /api/v1/seal/report-rights token 8012 /api/v1/seal/report-rights
GET /api/v1/seal/report-categories none 8012 /api/v1/seal/report-categories
POST /api/v1/seal/reports none 8012 /api/v1/seal/reports
GET /api/v1/seal/reports/0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e none 8012 /api/v1/seal/reports/0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e
POST /api/v1/seal/presentations none 8012 /api/v1/seal/presentations
GET /api/v1/seal/presentations/0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e none 8012 /api/v1/seal/presentations/0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e
GET /api/v1/seal/verify none 8012 /api/v1/seal/verify
GET /api/v1/seal/verify/assets/0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e/verifier.js none 8012 /api/v1/seal/verify/assets/0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e0b0e7f6e1b7a4c5e9c1e1f2a3b4c5d6e/verifier.js
GET /api/v1/seal/predicates/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e none 8012 /api/v1/seal/predicates/0b0e7f6e-1b7a-4c5e-9c1e-1f2a3b4c5d6e
POST /api/v1/notifications/devices token 8004 /api/v1/notifications/devices
ROUTES
}

driver_socket_table() {
  cat <<'ROUTES'
GET /ws/v1/matching/driver none 4000 /driver/websocket
GET /ws/v1/matching/driver/websocket none 4000 /driver/websocket
ROUTES
}

merchant_socket_table() {
  cat <<'ROUTES'
GET /ws/v1/matching/merchant none 4000 /merchant/websocket
GET /ws/v1/matching/merchant/websocket none 4000 /merchant/websocket
ROUTES
}

socket_table() {
  driver_socket_table
  merchant_socket_table
}

admin_routes() {
  admin_table > /tmp/admin_table
  while read -r method path auth port upstream; do
    [ -z "$method" ] && continue
    if [ "$SIDE" = staff ]; then
      reaches "$method" "$path" "$auth" "$port" "$upstream"
    else
      refused "$method" "$path" "$auth"
    fi
    if [ "$auth" = token ]; then
      token_not_read_from_query_or_cookie "$method" "$path"
    fi
  done < /tmp/admin_table
}

public_routes() {
  public_table > /tmp/public_table
  socket_table >> /tmp/public_table
  while read -r method path auth port upstream; do
    [ -z "$method" ] && continue
    reaches "$method" "$path" "$auth" "$port" "$upstream"
    if [ "$auth" = token ]; then
      token_not_read_from_query_or_cookie "$method" "$path"
    fi
  done < /tmp/public_table
}

edge_cases() {
  call GET /health none
  if [ "$status" = 200 ] && [ "$(cat /tmp/body)" = '{"status":"ok"}' ]; then
    ok "GET /health -> 200 {\"status\":\"ok\"}"
  else
    bad "GET /health -> $status $(cat /tmp/body)"
  fi

  printf '%s\n' \
    "Contact: https://github.com/WildanFrananda/kinetix-docs/security/advisories/new" \
    "Expires: 2027-10-21T00:00:00.000Z" \
    "Preferred-Languages: en, id" \
    "Canonical: https://$PUBLIC_API_HOST/.well-known/security.txt" \
    "Policy: https://docs.wildanfrananda.my.id/reference/report-a-vulnerability/" > /tmp/security.txt
  call GET /.well-known/security.txt none
  if [ "$status" = 200 ] \
    && [ "$(header content-type)" = "text/plain; charset=utf-8" ] \
    && cmp -s /tmp/security.txt /tmp/body; then
    ok "GET /.well-known/security.txt -> 200 text/plain, the RFC 9116 body byte for byte"
  else
    bad "GET /.well-known/security.txt -> $status $(header content-type) $(head -c 300 /tmp/body)"
  fi

  for socket in driver merchant; do
    upgrade_reaches "/ws/v1/matching/$socket/websocket" "/$socket/websocket"
    upgrade_reaches "/ws/v1/matching/$socket" "/$socket/websocket"
  done

  target https "$STORAGE_HOST" 8443
  call PUT /kinetix-uploads/probe.jpg none
  got="$(jq -r '"\(.request.port) \(.request.path) \(.request.headers.host)"' /tmp/body 2>/dev/null)"
  if [ "$status" = 200 ] && [ "$got" = "9000 /kinetix-uploads/probe.jpg $STORAGE_HOST:8443" ]; then
    ok "the storage host reaches :9000 with its Host kept"
  else
    bad "storage host -> $status $got"
  fi
  target https "$API_HOST" 8443

  reaches GET /api/v1/edge/flags none 8080 /api/v1/edge/flags
  reaches GET /api/v1/edge/flags token 8080 /api/v1/edge/flags
  reaches GET /api/v1/edge/waiting-room token 8080 /api/v1/edge/waiting-room
  call GET /api/v1/edge/waiting-room none
  if [ "$status" = 401 ]; then
    ok "GET /api/v1/edge/waiting-room without token -> 401 from jwt_authn"
  else
    bad "GET /api/v1/edge/waiting-room without token -> $status $(head -c 200 /tmp/body)"
  fi
  call GET /api/v1/edge/flags none -H "Authorization: Bearer invalid.token.here"
  if [ "$status" = 401 ]; then
    ok "GET /api/v1/edge/flags with forged bearer -> 401 from jwt_authn"
  else
    bad "GET /api/v1/edge/flags with forged bearer -> $status $(head -c 200 /tmp/body)"
  fi
  call GET /api/v1/orders/ORD-1 token -H "X-Kinetix-Experiment: order=canary"
  if [ "$status" = 200 ] && [ "$(echoed)" = "8080 GET /api/v1/orders/ORD-1" ]; then
    ok "https GET /api/v1/orders/ORD-1 with spoofed canary header -> :8080 edge_service (never bypasses edge)"
  else
    bad "https GET /api/v1/orders/ORD-1 with spoofed canary header -> $status $(echoed)"
  fi

  call OPTIONS /api/v1/products none \
    -H "Origin: $BROWSER_ORIGIN" \
    -H "Access-Control-Request-Method: POST" \
    -H "Access-Control-Request-Headers: authorization,x-kinetix-client,x-firebase-appcheck,x-turnstile-token"
  allowed="$(header access-control-allow-headers)"
  case "$status,$allowed" in
    200,*X-Kinetix-Client*X-Firebase-AppCheck*X-Turnstile-Token*)
      ok "a CORS preflight is allowed X-Kinetix-Client, X-Firebase-AppCheck and X-Turnstile-Token ($allowed)" ;;
    *)
      bad "CORS preflight -> $status, Access-Control-Allow-Headers: $allowed" ;;
  esac

  call OPTIONS /api/v1/sellers/applications none \
    -H "Origin: $BROWSER_ORIGIN" \
    -H "Access-Control-Request-Method: GET"
  if [ "$status" = 200 ] && [ "$(header access-control-allow-origin)" = "$BROWSER_ORIGIN" ]; then
    ok "a preflight to an admin-only route is answered by the cors plugin, which runs before the gate"
  else
    bad "preflight to an admin-only route -> $status"
  fi

  if [ "$SIDE" = staff ]; then
    call GET /api/v1/orders/sagas/needs-attention token
    if [ "$status" = 200 ] \
      && [ "$(header x-ratelimit-limit-minute)" = 100 ] \
      && [ -n "$(header x-request-id)" ]; then
      ok "an admin-only route keeps the per-address rate limit and the request id"
    else
      bad "admin-only route lost a plugin: $status limit=$(header x-ratelimit-limit-minute) id=$(header x-request-id)"
    fi

    call POST /api/v1/payment/gateway/midtrans/notifications none
    if [ "$status" = 200 ] && [ "$(header x-ratelimit-limit-minute)" = 600 ]; then
      ok "Midtrans' route keeps its own 600 a minute"
    else
      bad "Midtrans' route -> $status limit=$(header x-ratelimit-limit-minute)"
    fi

    call GET /api/v1/sellers/applications none
    if [ "$status" = 401 ]; then
      ok "an admin-only identity route still needs a token from the staff network (401)"
    else
      bad "GET /api/v1/sellers/applications without a token -> $status"
    fi
  else
    call GET /api/v1/sellers/applications none
    if [ "$status" = 401 ]; then
      ok "without a token, jwt answers 401 before the gate is consulted"
    else
      bad "GET /api/v1/sellers/applications without a token from outside -> $status"
    fi

    refused POST /api/v1/orders/ORD-1/complete token -H "X-Forwarded-For: $STAFF_ADDRESS"
    refused POST /api/v1/orders/ORD-1/complete token -H "X-Real-IP: $STAFF_ADDRESS"
    refused GET /api/v1/orders/search token -H "X-Forwarded-For: $STAFF_ADDRESS"
    refused GET /api/v1/orders/search token -H "X-Real-IP: $STAFF_ADDRESS"

    call GET /api/v1/orders/returns/needs-attention token
    if [ -n "$(jq -r '.request_id // empty' /tmp/body 2>/dev/null)" ] \
      && [ "$(jq -r 'keys | join(",")' /tmp/body 2>/dev/null)" = "message,request_id" ]; then
      ok "the gate's body is the gateway's error shape: {message, request_id}, no address"
    else
      bad "the gate's body: $(head -c 300 /tmp/body)"
    fi
  fi
}

verifies_against() {
  curl -sS --max-time 10 \
    --cacert "$2" \
    --connect-to "$1:$PORT:$GATEWAY_ADDRESS:$PORT" \
    -o /dev/null \
    -w '%{http_code}' \
    "https://$1:$PORT/" 2>/dev/null
}

presents_backoffice_certificate() {
  code="$(verifies_against "$BACKOFFICE_NAME" /work/backoffice-ca.pem)"
  if [ "$code" != 000 ]; then
    ok "TLS on $PORT with SNI $BACKOFFICE_NAME verifies against the backoffice CA: the backoffice host's own certificate ($code)"
  else
    bad "TLS on $PORT with SNI $BACKOFFICE_NAME does not verify against the backoffice CA"
  fi

  for other in /work/tls.pem /work/onion-ca.pem; do
    code="$(verifies_against "$BACKOFFICE_NAME" "$other")"
    if [ "$code" = 000 ]; then
      ok "TLS on $PORT with SNI $BACKOFFICE_NAME does not verify against $other: neither the default nor the onion's certificate"
    else
      bad "TLS on $PORT with SNI $BACKOFFICE_NAME verified against $other ($code)"
    fi
  done

  code="$(verifies_against "$API_HOST" /work/backoffice-ca.pem)"
  if [ "$code" = 000 ] && [ "$(verifies_against "$API_HOST" /work/tls.pem)" != 000 ]; then
    ok "TLS on $PORT with SNI $API_HOST still gets the default certificate, not the backoffice host's"
  else
    bad "TLS on $PORT with SNI $API_HOST verified against the backoffice CA ($code), or no longer against the default"
  fi
}

unrouted_table() {
  cat <<'ROUTES'
GET / none
GET /bff none
GET /bffx none
GET /BFF/session none
GET /bff/../api/v1/products none
GET /bff/%2e%2e/api/v1/products none
GET /health none
GET /.well-known/security.txt none
GET /.well-known/jwks.json none
GET /api/v1/products none
GET /api/v1/products/search none
POST /api/v1/categories none
POST /api/v1/auth/login none
POST /api/v1/payment/gateway/midtrans/notifications none
GET /api/v1/proofs/liabilities/latest token
POST /api/v1/notifications/devices token
GET /api/v1/sellers/applications token
GET /api/v1/matching/drivers token
POST /api/v1/orders/ORD-1/complete none
GET /api/v1/matching/driver/me token
GET /ws/v1/matching/driver/websocket none
ROUTES
}

browser_apps() {
  target https "$API_HOST" 8443

  reaches GET /api/v1/edge/flags none 8080 /api/v1/edge/flags
  reaches GET /api/v1/edge/flags token 8080 /api/v1/edge/flags
  reaches GET /api/v1/edge/waiting-room token 8080 /api/v1/edge/waiting-room
  call GET /api/v1/edge/waiting-room none
  if [ "$status" = 401 ]; then
    ok "GET /api/v1/edge/waiting-room without token -> 401 from jwt_authn"
  else
    bad "GET /api/v1/edge/waiting-room without token -> $status $(head -c 200 /tmp/body)"
  fi
  call GET /api/v1/edge/flags none -H "Authorization: Bearer invalid.token.here"
  if [ "$status" = 401 ]; then
    ok "GET /api/v1/edge/flags with forged bearer -> 401 from jwt_authn"
  else
    bad "GET /api/v1/edge/flags with forged bearer -> $status $(head -c 200 /tmp/body)"
  fi
  call GET /api/v1/orders/ORD-1 token -H "X-Kinetix-Experiment: order=canary"
  if [ "$status" = 200 ] && [ "$(echoed)" = "8080 GET /api/v1/orders/ORD-1" ]; then
    ok "https GET /api/v1/orders/ORD-1 with spoofed canary header -> :8080 edge_service (never bypasses edge)"
  else
    bad "https GET /api/v1/orders/ORD-1 with spoofed canary header -> $status $(echoed)"
  fi
  call GET /tiles/basemap.pmtiles none -H "Range: bytes=0-16383"
  if [ "$status" = 404 ] && [ "$(message)" = "no Route matched with those values" ] && [ -z "$(header x-echo-host)" ]; then
    ok "$API_HOST /tiles/basemap.pmtiles -> gateway's 404: the map tiles are on the backoffice's faces only"
  else
    bad "$API_HOST /tiles/basemap.pmtiles -> $status $(head -c 200 /tmp/body) Host '$(header x-echo-host)' (wanted gateway's 404)"
  fi

  unrouted_table > /tmp/unrouted_table
  for app in "$BACKOFFICE_NAME" "$SELLER_NAME"; do
    if [ "$app" = "$BACKOFFICE_NAME" ]; then
      target https "$app" 8443 /work/backoffice-ca.pem
      presents_backoffice_certificate
    else
      target https "$app" 8443
    fi

    while read -r method path auth; do
      [ -z "$method" ] && continue
      outside_bff "$app" "$method" "$path" "$auth"
    done < /tmp/unrouted_table

    outside_bff "$app" GET /api/v1/products none -H "Host: $app"
    outside_bff "$app" GET /api/v1/products none -H "Host: $app:9999"

    if [ "$app" = "$BACKOFFICE_NAME" ] && [ "$SIDE" != staff ]; then
      refused GET /bff/session none
      refused POST /bff/login none -H "Content-Type: application/json" -d '{}'
      refused POST /bff/login none -H "X-Forwarded-For: $STAFF_ADDRESS"
      refused POST /bff/login none -H "X-Real-IP: $STAFF_ADDRESS"
      refused GET /bff/session none -H "Host: $app"
      refused GET /tiles/basemap.pmtiles none -H "Range: bytes=0-16383"
      refused GET /tiles/basemap.json none
      refused GET /tiles/basemap.pmtiles none -H "Range: bytes=0-16383" -H "X-Forwarded-For: $STAFF_ADDRESS"
      refused GET /tiles/basemap.pmtiles none -H "Range: bytes=0-16383" -H "X-Real-IP: $STAFF_ADDRESS"
      refused GET /assets/index.js none
      refused GET /map/style.json none

      upper="$(printf '%s' "$app" | tr '[:lower:]' '[:upper:]')"
      call GET /bff/session none -H "Host: $upper:8443"
      if [ "$status" != 200 ] && [ "$(jq -r 'has("request")' /tmp/body 2>/dev/null)" != true ]; then
        ok "$upper:8443/bff/session from outside -> $status, not the edge"
      else
        bad "$upper:8443/bff/session from outside reached the edge"
      fi
      continue
    fi

    reaches_edge GET /bff/session
    reaches_edge POST /bff/login -H "Content-Type: application/json" -d '{}'
    reaches_edge POST /bff/2fa/verify -H "Origin: $BROWSER_ORIGIN"
    reaches_edge DELETE /bff/api/v1/notifications/devices
    reaches_edge GET /bff/api/v1/orders/ORD-1 -H "Origin: $BROWSER_ORIGIN"
    reaches_edge OPTIONS /bff/login \
      -H "Origin: $BROWSER_ORIGIN" \
      -H "Access-Control-Request-Method: POST"

    call GET /bff/session none -H "Host: $app"
    if [ "$status" = 200 ] && [ "$(jq -r '"\(.request.port) \(.request.headers.host)"' /tmp/body)" = "8080 $app" ]; then
      ok "$app without a port in Host still reaches the edge, Host kept"
    else
      bad "$app without a port in Host -> $status $(head -c 200 /tmp/body)"
    fi

    call GET /bff/session token
    if [ "$status" = 200 ] && [ "$(jq -r '.request.headers.authorization' /tmp/body)" = "Bearer $TOKEN" ]; then
      ok "$app /bff/ carries no jwt plugin: the edge decides (a bearer passes through untouched)"
    else
      bad "$app /bff/session with a bearer -> $status"
    fi

    if [ "$app" = "$BACKOFFICE_NAME" ]; then
      serves_tiles
    else
      static_asset_limit /assets/index.js
      app_route_not_tiles /
      call GET /tiles/basemap.pmtiles none -H "Range: bytes=0-16383"
      if [ "$(header x-echo-host)" = "kinetix-seller-web:8080" ] && [ "$(header x-ratelimit-limit-minute)" = 100 ]; then
        ok "$app /tiles/basemap.pmtiles -> seller app with app limit 100, never backoffice tiles"
      else
        bad "$app /tiles/basemap.pmtiles -> $status host '$(header x-echo-host)' limit '$(header x-ratelimit-limit-minute)' (wanted seller app with limit 100)"
      fi
    fi
  done
}

misdirected_twins() {
  misdirected GET /api/v1/products none -H "Host: $INTERNAL_HOST"
  misdirected GET /api/v1/products none -H "Host: $INTERNAL_HOST:8000"
  misdirected POST /api/v1/orders/ORD-1/complete none -H "Host: $INTERNAL_HOST"
  misdirected POST /api/v1/categories none -H "Host: $INTERNAL_HOST"
  misdirected GET /api/v1/sellers/applications none -H "Host: $INTERNAL_HOST"
  misdirected GET /api/v1/matching/drivers token -H "Host: $INTERNAL_HOST"
  misdirected POST /api/v1/warehouse/bins none -H "Host: $INTERNAL_HOST:8000"
  upgrade /ws/v1/matching/merchant/websocket -H "Host: $INTERNAL_HOST"
  misdirected_answer GET /ws/v1/matching/merchant/websocket
  upgrade /ws/v1/matching/merchant -H "Host: $INTERNAL_HOST:8000"
  misdirected_answer GET /ws/v1/matching/merchant

  call GET / none -H "Host: $ONION_NAME"
  misdirected_answer GET / "the onion address"
  call GET /bff/session none -H "Host: $ONION_NAME"
  misdirected_answer GET /bff/session "the onion address"
  call POST /bff/login none -H "Host: $ONION_NAME" -H "Content-Type: application/json" -d '{}'
  misdirected_answer POST /bff/login "the onion address"
  call GET /tiles/basemap.pmtiles none -H "Host: $ONION_NAME" -H "Range: bytes=0-16383"
  misdirected_answer GET /tiles/basemap.pmtiles "the onion address"

  call POST /api/v1/orders/ORD-1/complete none -H "Host: KINETIX-API-GATEWAY"
  if [ "$status" = 421 ] || { [ "$status" = 403 ] && [ "$SIDE" != staff ]; } || { [ "$status" = 200 ] && [ "$SIDE" = staff ] && listener_matches; }; then
    ok "TLS naming the internal host in capitals -> $status: a twin's guard or the TLS route, never a twin's upstream"
  else
    bad "TLS naming the internal host in capitals -> $status $(head -c 200 /tmp/body)"
  fi
}

plaintext_twins() {
  target http "$INTERNAL_HOST" 8000
  admin_table > /tmp/plain_table
  public_table >> /tmp/plain_table
  while read -r method path auth port upstream; do
    [ -z "$method" ] && continue
    reaches "$method" "$path" "$auth" "$port" "$upstream"
    if [ "$auth" = token ]; then
      call "$method" "$path" none
      if [ "$status" = 401 ]; then
        ok "plaintext $method $path without a token -> 401 from the twin's jwt"
      else
        bad "plaintext $method $path without a token -> $status $(head -c 200 /tmp/body)"
      fi
      token_not_read_from_query_or_cookie "$method" "$path"
    fi
  done < /tmp/plain_table

  merchant_socket_table > /tmp/socket_table
  while read -r method path auth port upstream; do
    [ -z "$method" ] && continue
    reaches "$method" "$path" "$auth" "$port" "$upstream"
  done < /tmp/socket_table
  upgrade_reaches /ws/v1/matching/merchant/websocket /merchant/websocket
  upgrade_reaches /ws/v1/matching/merchant /merchant/websocket

  driver_socket_table > /tmp/socket_table
  while read -r method path auth port upstream; do
    [ -z "$method" ] && continue
    needs_tls "$method" "$path" "$auth"
    socket="$path"
    upgrade "$socket"
    needs_tls_answer GET "$socket (upgrade)"
  done < /tmp/socket_table
  needs_tls GET /health none
  needs_tls GET /.well-known/security.txt none
  needs_tls GET /api/v1/edge/flags none
  needs_tls GET /api/v1/edge/waiting-room none

  for name in "$API_HOST" "$STORAGE_HOST" "$BACKOFFICE_NAME" "$SELLER_NAME"; do
    target http "$name" 8000
    if [ "$name" = "$API_HOST" ]; then
      needs_tls GET /api/v1/products none
      needs_tls POST /api/v1/orders/ORD-1/complete none
    elif [ "$name" = "$STORAGE_HOST" ]; then
      needs_tls PUT /kinetix-uploads/probe.jpg none
    else
      needs_tls GET /bff/session none
      needs_tls GET /api/v1/products none
      needs_tls GET /tiles/basemap.pmtiles none
    fi
    if [ "$name" != "$STORAGE_HOST" ]; then
      upgrade /ws/v1/matching/merchant/websocket
      needs_tls_answer GET "/ws/v1/matching/merchant/websocket (upgrade)"
    fi
  done
  target http "$INTERNAL_HOST" 8000

  call GET /bff/session none
  if [ "$status" = 404 ] && [ "$(message)" = "no Route matched with those values" ]; then
    ok "plaintext /bff/ on the internal host -> gateway's 404: the edge is never reached through the twins"
  else
    bad "plaintext /bff/session on the internal host -> $status $(head -c 200 /tmp/body)"
  fi

  reaches_canary() {
    method="$1"; path="$2"; exp_val="$3"; canary_port="$4"
    call "$method" "$path" token -H "X-Kinetix-Experiment: $exp_val"
    if [ "$status" = 200 ] && [ "$(echoed)" = "$canary_port $method $path" ]; then
      ok "http $method $path ($exp_val) -> canary :$canary_port"
    else
      bad "http $method $path ($exp_val) -> $status $(echoed) (wanted :$canary_port $method $path)"
    fi
  }
  reaches_canary GET /api/v1/orders/ORD-1 order=canary 18001
  reaches_canary GET /api/v1/cart order=canary 18001
  reaches_canary GET /api/v1/payment/wallet/customer payment=canary 18003
  reaches_canary GET /api/v1/couriers/applications identity=canary 15000

  call GET /api/v1/products none -H "X-Forwarded-For: 198.51.100.23" -H "X-Request-Id: probe-forwarded-1"
  got="$(jq -r '"\(.request.headers["x-forwarded-for"])|\(.request.headers["x-real-ip"])|\(.request.headers["x-request-id"])|\(.request.headers["x-forwarded-proto"])"' /tmp/body 2>/dev/null)"
  if [ "$status" = 200 ] && [ "$got" = "198.51.100.23, $CLIENT_ADDRESS|$CLIENT_ADDRESS|probe-forwarded-1|https" ]; then
    ok "the edge's X-Forwarded-For reaches the upstream intact with the gateway's peer appended, X-Forwarded-Proto https ($got)"
  else
    bad "forwarded headers through a twin: $status '$got'"
  fi

  call GET /api/v1/products none -H "X-Forwarded-For: 198.51.100.23, 203.0.113.9"
  got="$(jq -r '.request.headers["x-forwarded-for"]' /tmp/body 2>/dev/null)"
  if [ "$got" = "198.51.100.23, 203.0.113.9, $CLIENT_ADDRESS" ]; then
    ok "a longer X-Forwarded-For is kept whole, the gateway only appends ($got)"
  else
    bad "a longer X-Forwarded-For -> '$got'"
  fi

  limited=0
  attempt=0
  while [ "$attempt" -lt 120 ]; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
      --resolve "$NAME:$PORT:$GATEWAY_ADDRESS" \
      "$SCHEME://$NAME:$PORT/api/v1/pricing/vouchers")"
    [ "$code" = 200 ] || limited=$((limited + 1))
    attempt=$((attempt + 1))
  done
  if [ "$limited" -eq 0 ]; then
    ok "120 plaintext requests in a burst from one address: none limited (twins carry no rate limit)"
  else
    bad "$limited of 120 plaintext requests were not 200"
  fi
}

reaches_onion_edge() {
  method="$1"
  path="$2"
  shift 2
  call "$method" "$path" none -H "Host: $ONION_NAME" "$@"
  got="$(jq -r '"\(.request.port) \(.request.method) \(.request.path) \(.request.headers.host) \(.request.headers["x-forwarded-proto"])"' /tmp/body 2>/dev/null)"
  want="8080 $method $path $ONION_NAME https"
  if [ "$status" = 200 ] \
    && [ "$got" = "$want" ] \
    && [ "$(header x-ratelimit-limit-minute)" = "$BACKOFFICE_BFF_LIMIT" ] \
    && [ -z "$(header access-control-allow-origin)" ]; then
    ok "onion https:8444 $method $path -> the edge :8080 with the onion Host kept, X-Forwarded-Proto https, limit $BACKOFFICE_BFF_LIMIT, no CORS, no staff gate"
  else
    bad "onion https:8444 $method $path -> $status '$got' limit '$(header x-ratelimit-limit-minute)' acao '$(header access-control-allow-origin)' (wanted '$want' limit $BACKOFFICE_BFF_LIMIT)"
  fi
}

redirected() {
  method="$1"
  path="$2"
  shift 2
  call "$method" "$path" none "$@"
  want="https://$ONION_NAME$path"
  if [ "$status" = 308 ] \
    && [ "$(header location)" = "$want" ] \
    && [ "$(jq -r 'has("request")' /tmp/body 2>/dev/null)" != true ] \
    && [ -z "$(header x-echo-host)" ] \
    && ! grep -qi -e openresty -e envoy -e nginx /tmp/body \
    && [ -z "$(header x-ratelimit-limit-minute)" ]; then
    ok "onion http:8081 $method $path -> 308 to https://<the onion address>$path, nothing forwarded, no engine named"
  else
    bad "onion http:8081 $method $path -> $status Location '$(header location)' $(head -c 200 /tmp/body) (wanted 308 to https://<the onion address>$path, no port)"
  fi
}

onion_face() {
  target https "$ONION_NAME" 8444 /work/onion-ca.pem
  call GET /bff/session none
  if [ "$status" = 200 ]; then
    ok "TLS on 8444 for the onion address presents its own certificate: it verifies against the onion CA"
  else
    bad "TLS on 8444 for the onion address did not verify against the onion CA: $(head -c 200 /tmp/body)"
  fi

  reaches_onion_edge GET /bff/session
  reaches_onion_edge POST /bff/login -H "Content-Type: application/json" -d '{}'
  reaches_onion_edge POST /bff/2fa/verify -H "Origin: https://$ONION_NAME"
  reaches_onion_edge GET /bff/api/v1/orders/ORD-1
  reaches_onion_edge DELETE /bff/api/v1/notifications/devices

  call GET /bff/session token -H "Host: $ONION_NAME"
  if [ "$status" = 200 ] && [ "$(jq -r '.request.headers.authorization' /tmp/body)" = "Bearer $TOKEN" ]; then
    ok "onion /bff/ carries no jwt plugin: the edge decides (a bearer passes through untouched)"
  else
    bad "onion /bff/session with a bearer -> $status"
  fi

  unrouted_table > /tmp/unrouted_table
  while read -r method path auth; do
    [ -z "$method" ] && continue
    reaches_app "$method" "$path" "$auth" -H "Host: $ONION_NAME"
  done < /tmp/unrouted_table

  call GET / none -H "Host: $ONION_NAME"
  if [ "$status" = 200 ] && [ "$(header x-ratelimit-limit-minute)" = 100 ]; then
    ok "onion app route carries its own per-address limit"
  else
    bad "onion / -> $status limit '$(header x-ratelimit-limit-minute)'"
  fi

  call GET /assets/index.js none -H "Host: $ONION_NAME"
  if [ "$status" = 200 ] && [ "$(header x-ratelimit-limit-minute)" = "$ASSET_LIMIT" ]; then
    ok "onion /assets/ route carries its own static asset limit ($ASSET_LIMIT)"
  else
    bad "onion /assets/index.js -> $status limit '$(header x-ratelimit-limit-minute)'"
  fi

  call GET /map/style.json none -H "Host: $ONION_NAME"
  if [ "$status" = 200 ] && [ "$(header x-ratelimit-limit-minute)" = "$ASSET_LIMIT" ]; then
    ok "onion /map/ route carries its own static asset limit ($ASSET_LIMIT)"
  else
    bad "onion /map/style.json -> $status limit '$(header x-ratelimit-limit-minute)'"
  fi

  TILE_HOST="$ONION_NAME"
  serves_tiles
  TILE_HOST=""

  upper="$(printf '%s' "$ONION_NAME" | tr '[:lower:]' '[:upper:]')"
  call GET /bff/session none -H "Host: $upper"
  if [ "$status" != 200 ] && [ "$(jq -r 'has("request")' /tmp/body 2>/dev/null)" != true ]; then
    ok "the onion address in capitals on 8444 -> $status, neither the edge nor the app"
  else
    bad "the onion address in capitals on 8444 reached an upstream: $(head -c 200 /tmp/body)"
  fi

  target http "$ONION_NAME" 8081
  redirected GET / -H "Host: $ONION_NAME"
  redirected GET /bff/session -H "Host: $ONION_NAME"
  redirected POST /bff/login -H "Host: $ONION_NAME" -H "Content-Type: application/json" -d '{}'
  redirected GET "/api/v1/products?page=2&q=a%20b" -H "Host: $ONION_NAME"
  redirected GET /bff/../api/v1/products -H "Host: $ONION_NAME"
  redirected GET /assets/index.js -H "Host: $ONION_NAME:80"
  redirected GET /bff/session -H "Host: $ONION_NAME:8081"
  redirected GET /tiles/basemap.pmtiles -H "Host: $ONION_NAME" -H "Range: bytes=0-16383"
  redirected GET /tiles/basemap.json -H "Host: $ONION_NAME"

  call GET /bff/session none -H "Host: $upper"
  if [ "$status" != 200 ] && [ "$status" != 308 ] && [ "$(jq -r 'has("request")' /tmp/body 2>/dev/null)" != true ]; then
    ok "the onion address in capitals on 8081 -> $status, neither a redirect nor an upstream"
  else
    bad "the onion address in capitals on 8081 -> $status $(head -c 200 /tmp/body)"
  fi

  target http "$API_HOST" 8081
  needs_tls GET /api/v1/products none
  needs_tls POST /api/v1/orders/ORD-1/complete none
  target http "$BACKOFFICE_NAME" 8081
  needs_tls GET /bff/session none
  needs_tls GET / none
  needs_tls GET /tiles/basemap.pmtiles none
  target http "$SELLER_NAME" 8081
  needs_tls GET /bff/session none

  target http "$INTERNAL_HOST" 8081
  misdirected GET /api/v1/products none
  misdirected GET /api/v1/sellers/applications token

  target http "$INTERNAL_HOST" 8000
  call GET /bff/session none -H "Host: $ONION_NAME"
  misdirected_answer GET /bff/session "the onion address"
  call GET / none -H "Host: $ONION_NAME"
  misdirected_answer GET / "the onion address"
  call GET /tiles/basemap.pmtiles none -H "Host: $ONION_NAME" -H "Range: bytes=0-16383"
  misdirected_answer GET /tiles/basemap.pmtiles "the onion address"

  target https "$ONION_NAME" 8443 /work/onion-ca.pem
  call GET /bff/session none -H "Host: $ONION_NAME"
  misdirected_answer GET /bff/session "the onion address, SNI included"
  call GET / none -H "Host: $ONION_NAME"
  misdirected_answer GET / "the onion address, SNI included"
  call GET /tiles/basemap.pmtiles none -H "Host: $ONION_NAME" -H "Range: bytes=0-16383"
  misdirected_answer GET /tiles/basemap.pmtiles "the onion address, SNI included"

  target https "$API_HOST" 8444
  misdirected GET /api/v1/products none -H "Host: $INTERNAL_HOST"
  refused GET /api/v1/orders/sagas/needs-attention token
  reaches GET /api/v1/products none 8000 /api/products
  target https "$BACKOFFICE_NAME" 8444 /work/backoffice-ca.pem
  presents_backoffice_certificate
  refused GET /bff/session none
  refused GET / none
  refused GET /tiles/basemap.pmtiles none -H "Range: bytes=0-16383"
}

tls_handshake() {
  tls_name="$1"
  tls_port="$2"
  tls_ca="$3"
  shift 3
  openssl s_client \
    -connect "$GATEWAY_ADDRESS:$tls_port" \
    -servername "$tls_name" \
    -CAfile "$tls_ca" \
    -verify_hostname "$tls_name" \
    -verify_return_error \
    "$@" </dev/null 2>&1
}

negotiated_group() {
  awk '
    { gsub(/\r/, "") }
    /^Negotiated TLS1\.3 group:[ \t]*/ {
      sub(/^Negotiated TLS1\.3 group:[ \t]*/, "")
      gsub(/[ \t]/, "")
      group = $0
    }
    /^(Peer|Server) Temp Key:[ \t]*/ && temp == "" {
      line = $0
      sub(/^(Peer|Server) Temp Key:[ \t]*/, "", line)
      n = split(line, parts, /,[ \t]*/)
      if (parts[1] == "ECDH" && n >= 2) {
        temp = parts[2]
      } else {
        temp = parts[1]
      }
      gsub(/[ \t]/, "", temp)
    }
    END {
      if (group != "") print group
      else if (temp != "") print temp
    }
  '
}

negotiated_protocol() {
  sed -n 's/^New, \(TLSv[0-9.]*\),.*/\1/p' | head -n 1 | tr -d '\r '
}

tls_group_matches() {
  case "$1,$2" in
    X25519MLKEM768,X25519MLKEM768 | X25519,X25519) return 0 ;;
    P-256,secp256r1 | P-256,prime256v1 | P-256,P-256) return 0 ;;
  esac
  return 1
}

tls_identity_pqc() {
  identity="$1"
  name="$2"
  port="$3"
  ca="$4"

  for offered in X25519MLKEM768:X25519:P-256 X25519MLKEM768 X25519 P-256; do
    output="$(tls_handshake "$name" "$port" "$ca" -tls1_3 -groups "$offered")"
    expected="${offered%%:*}"
    group="$(printf '%s\n' "$output" | negotiated_group)"
    protocol="$(printf '%s\n' "$output" | negotiated_protocol)"
    if printf '%s\n' "$output" | grep -qF 'Verify return code: 0 (ok)' \
      && [ "$protocol" = TLSv1.3 ] \
      && tls_group_matches "$expected" "$group"; then
      ok "TLS 1.3 to $identity ($name:$port) offering $offered -> $group, verified"
    else
      bad "TLS 1.3 to $identity ($name:$port) offering $offered -> protocol '$protocol' group '$group' (wanted $expected): $(printf '%s\n' "$output" | tail -n 3 | tr '\n' ' ')"
    fi
  done

  output="$(tls_handshake "$name" "$port" "$ca" -tls1_2)"
  protocol="$(printf '%s\n' "$output" | negotiated_protocol)"
  if printf '%s\n' "$output" | grep -qF 'Verify return code: 0 (ok)' && [ "$protocol" = TLSv1.2 ]; then
    ok "TLS 1.2 to $identity ($name:$port) still negotiates, verified"
  else
    bad "TLS 1.2 to $identity ($name:$port) -> protocol '$protocol': $(printf '%s\n' "$output" | tail -n 3 | tr '\n' ' ')"
  fi

  output="$(tls_handshake "$name" "$port" "$ca" -tls1_1 -cipher 'ALL:@SECLEVEL=0')"
  if printf '%s\n' "$output" | grep -qiE 'alert protocol version|alert handshake failure|wrong version number' \
    && printf '%s\n' "$output" | grep -qF 'New, (NONE), Cipher is (NONE)'; then
    ok "TLS 1.1 to $identity ($name:$port) is refused by the server"
  else
    bad "TLS 1.1 to $identity ($name:$port) was not refused by the server: $(printf '%s\n' "$output" | tail -n 3 | tr '\n' ' ')"
  fi
}

tls_pqc() {
  tls_identity_pqc "the public API" "$API_HOST" 8443 /work/tls.pem
  tls_identity_pqc "the backoffice host" "$BACKOFFICE_NAME" 8443 /work/backoffice-ca.pem
  tls_identity_pqc "the onion address" "$ONION_NAME" 8444 /work/onion-ca.pem
}

envoy_metric_value() {
  local metric="$1"
  local prefix="$2"
  local extra="${3:-}"
  if [ -n "$extra" ]; then
    awk -v m="$metric" -v p="$prefix" -v e="$extra" \
      '$0 ~ "^" m "\\{" && index($0, "envoy_http_conn_manager_prefix=\"" p "\"") && index($0, e) { sum += $NF } END { printf "%d\n", sum + 0 }' /tmp/envoy-metrics
  else
    awk -v m="$metric" -v p="$prefix" \
      '$0 ~ "^" m "\\{" && index($0, "envoy_http_conn_manager_prefix=\"" p "\"") { sum += $NF } END { printf "%d\n", sum + 0 }' /tmp/envoy-metrics
  fi
}

metrics_after() {
  curl -sS --max-time 10 "http://$GATEWAY_ADDRESS:8100/metrics" > /tmp/raw-metrics
  grep '^envoy_http_downstream_rq' /tmp/raw-metrics > /tmp/envoy-metrics
  public_total="$(envoy_metric_value envoy_http_downstream_rq_completed public_https)"
  backoffice_total="$(envoy_metric_value envoy_http_downstream_rq_completed backoffice_https)"
  internal_total="$(envoy_metric_value envoy_http_downstream_rq_completed internal_http)"
  onion_https_total="$(envoy_metric_value envoy_http_downstream_rq_completed onion_https)"
  onion_redirect_total="$(envoy_metric_value envoy_http_downstream_rq_completed onion_redirect)"
  case "$1" in
    tls)
      if [ "$public_total" -gt 0 ] && [ "$backoffice_total" -gt 0 ] && [ "$internal_total" = 0 ]; then
        ok "after every TLS group: public_https ($public_total) and backoffice_https ($backoffice_total) served, internal_http served 0"
      else
        bad "after TLS groups: public_https=$public_total backoffice_https=$backoffice_total internal_http=$internal_total"
      fi
      if [ "$onion_https_total" = 0 ] && [ "$onion_redirect_total" = 0 ]; then
        ok "after every TLS group: onion_https and onion_redirect served 0"
      else
        bad "after TLS groups: onion_https=$onion_https_total onion_redirect=$onion_redirect_total"
      fi ;;
    plaintext)
      internal_2xx="$(envoy_metric_value envoy_http_downstream_rq_xx internal_http 'envoy_response_code_class="2"')"
      onion_2xx="$(envoy_metric_value envoy_http_downstream_rq_xx onion_https 'envoy_response_code_class="2"')"
      onion_3xx="$(envoy_metric_value envoy_http_downstream_rq_xx onion_https 'envoy_response_code_class="3"')"
      redirect_3xx="$(envoy_metric_value envoy_http_downstream_rq_xx onion_redirect 'envoy_response_code_class="3"')"
      if [ "$internal_2xx" -gt 0 ]; then
        ok "internal_http served $internal_2xx 2xx responses on the plaintext listener"
      else
        bad "internal_http served 0 2xx responses"
      fi
      if [ "$onion_2xx" -gt 0 ] && [ "$onion_3xx" -gt 0 ] && [ "$redirect_3xx" -gt 0 ]; then
        ok "onion listeners served $onion_2xx 2xx and $onion_3xx 3xx on 8444, plus $redirect_3xx 3xx redirects on 8081"
      else
        bad "onion metrics incomplete: onion_2xx=$onion_2xx onion_3xx=$onion_3xx redirect_3xx=$redirect_3xx"
      fi ;;
  esac
}

wait_for_gateway() {
  attempt=0
  while [ "$attempt" -lt 60 ]; do
    call GET /api/v1/products none
    if [ "$status" = 200 ]; then
      return 0
    fi

    attempt=$((attempt + 1))
    sleep 1
  done

  echo "the gateway never routed a request to the echo upstream (last status $status)"
  return 1
}

case "$GROUP" in
  wait) wait_for_gateway; exit $? ;;
  admin) admin_routes ;;
  public) public_routes ;;
  edge) edge_cases ;;
  browser) browser_apps ;;
  misdirected) misdirected_twins ;;
  plaintext) plaintext_twins ;;
  onion) onion_face ;;
  metrics-tls) metrics_after tls ;;
  tls-pqc) tls_pqc ;;
  metrics-plaintext) metrics_after plaintext ;;
  *) echo "unknown group $GROUP"; exit 2 ;;
esac

echo "  $SIDE/$GROUP: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
