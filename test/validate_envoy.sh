#!/usr/bin/env bash
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PKL_BIN="${PKL_BIN:-$(which pkl 2>/dev/null || echo "/opt/homebrew/bin/pkl")}"
ENVOY_IMAGE="${ENVOY_IMAGE:-envoyproxy/envoy:v1.40.2@sha256:8de97e654644827d62afdbf7e1d3dc9fee01a8690d410dd1c63a30dc6b6cecbb}"

if [ ! -x "$PKL_BIN" ]; then
  echo "Error: pkl executable not found. Install pkl or set PKL_BIN." >&2
  exit 1
fi

TMP_DIR="$(mktemp -d /tmp/kx-envoy-test-XXXXXX)"
trap 'rm -rf "$TMP_DIR"' EXIT

pass=0
fail=0

ok()  { printf '  \033[32m✓\033[0m %s\n' "$*"; pass=$((pass + 1)); }
bad() { printf '  \033[31m✗\033[0m %s\n' "$*"; fail=$((fail + 1)); }

ONION_HOST="kinetixgatewayciabcdefghijklmnopqrstuvwxyz234567abcdefgh.onion"
API_HOST="api.ci.invalid"
BACKOFFICE_HOST="backoffice.ci.invalid"
SELLER_HOST="seller.ci.invalid"
STORAGE_HOST="storage.ci.invalid"

echo "==> Generating throwaway cryptographic material..."
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out "$TMP_DIR/jwt-private.pem" 2>/dev/null
openssl pkey -in "$TMP_DIR/jwt-private.pem" -pubout -out "$TMP_DIR/jwt-public.pem" 2>/dev/null

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
  -subj "/CN=$ONION_HOST" -addext "subjectAltName=DNS:$ONION_HOST" \
  -keyout "$TMP_DIR/onion.key" -out "$TMP_DIR/onion.pem" 2>/dev/null

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
  -subj "/CN=$BACKOFFICE_HOST" -addext "subjectAltName=DNS:$BACKOFFICE_HOST" \
  -keyout "$TMP_DIR/backoffice.key" -out "$TMP_DIR/backoffice.pem" 2>/dev/null

openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 1 \
  -subj "/CN=$API_HOST" -addext "subjectAltName=DNS:$API_HOST" \
  -keyout "$TMP_DIR/gateway-tls.key" -out "$TMP_DIR/gateway-tls.crt" 2>/dev/null

render_envoy() {
  local storage_arg=""
  if [ -n "${1:-}" ]; then
    storage_arg="-p storageHost=$1"
  fi
  local out_file="$2"

  "$PKL_BIN" eval \
    -p identityJwtPublicKey="$(cat "$TMP_DIR/jwt-public.pem")" \
    -p jwtIssuer="https://identity.ci.invalid" \
    -p corsOrigins="https://app.ci.invalid,https://seller.ci.invalid" \
    -p staffRanges="10.8.0.0/24,192.168.1.0/24" \
    -p publicApiHost="$API_HOST" \
    -p backofficeHost="$BACKOFFICE_HOST" \
    -p sellerHost="$SELLER_HOST" \
    -p backofficeOnionHost="$ONION_HOST" \
    -p backofficeOnionTlsCertFile="$TMP_DIR/onion.pem" \
    -p backofficeOnionTlsKeyFile="$TMP_DIR/onion.key" \
    -p backofficeTlsCertFile="$TMP_DIR/backoffice.pem" \
    -p backofficeTlsKeyFile="$TMP_DIR/backoffice.key" \
    $storage_arg \
    ${ORDER_CANARY_ARG:-} \
    ${PAYMENT_CANARY_ARG:-} \
    ${IDENTITY_CANARY_ARG:-} \
    -f yaml \
    -o "$out_file" \
    "$HERE/config/envoy.pkl"
}

echo "==> Rendering base Envoy configuration (no optional canary clusters)..."
render_envoy "$STORAGE_HOST" "$TMP_DIR/envoy-base.yaml"
if grep -q "order_service_canary" "$TMP_DIR/envoy-base.yaml"; then
  bad "Base config unexpectedly rendered canary clusters"
else
  ok "Base config omits canary clusters when canary hosts are unset"
fi

echo "==> Rendering Envoy configuration with storage and canary clusters..."
ORDER_CANARY_ARG="-p orderCanaryHost=kinetix-order-canary:8001"
PAYMENT_CANARY_ARG="-p paymentCanaryHost=kinetix-payment-canary:8003"
IDENTITY_CANARY_ARG="-p identityCanaryHost=kinetix-identity-canary:5000"
render_envoy "$STORAGE_HOST" "$TMP_DIR/envoy-full.yaml"
ok "Pkl evaluation succeeded (rendered $(wc -l < "$TMP_DIR/envoy-full.yaml") lines)"

echo "==> Verifying structural invariants..."

expected_clusters=(
  "envoy_admin"
  "edge_service"
  "backoffice_app"
  "seller_app"
  "identity_service"
  "catalog_service"
  "search_service"
  "warehouse_service"
  "matching_service"
  "matching_merchant_socket"
  "matching_events_socket"
  "pricing_service"
  "order_service"
  "review_service"
  "payment_service"
  "notary_service"
  "seal_service"
  "quantum_service"
  "notification_service"
  "communication_service"
  "storage_service"
  "order_service_canary"
  "payment_service_canary"
  "identity_service_canary"
)

for cluster in "${expected_clusters[@]}"; do
  if grep -q "name: $cluster" "$TMP_DIR/envoy-full.yaml"; then
    ok "Cluster '$cluster' is defined"
  else
    bad "Cluster '$cluster' is missing"
  fi
done

expected_listeners=(
  "public_tls"
  "internal_http"
  "onion_redirect"
  "onion_tls"
  "status_http"
)

for listener in "${expected_listeners[@]}"; do
  if grep -q "name: $listener" "$TMP_DIR/envoy-full.yaml"; then
    ok "Listener '$listener' is defined"
  else
    bad "Listener '$listener' is missing"
  fi
done

if grep -q "envoy.filters.http.jwt_authn" "$TMP_DIR/envoy-full.yaml"; then
  ok "JWT authn filter is present"
else
  bad "JWT authn filter is missing"
fi

if grep -q "envoy.filters.http.rbac" "$TMP_DIR/envoy-full.yaml"; then
  ok "RBAC filter is present"
else
  bad "RBAC filter is missing"
fi

if grep -q "envoy.filters.http.local_ratelimit" "$TMP_DIR/envoy-full.yaml"; then
  ok "Local rate limiting filter is present"
else
  bad "Local rate limiting filter is missing"
fi

if grep -q "status: 200" "$TMP_DIR/envoy-full.yaml" && grep -q '{"status":"ok"}' "$TMP_DIR/envoy-full.yaml"; then
  ok "Health direct response is present"
else
  bad "Health direct response is missing"
fi

if grep -q "Contact: https://github.com/WildanFrananda" "$TMP_DIR/envoy-full.yaml"; then
  ok "security.txt direct response is present"
else
  bad "security.txt direct response is missing"
fi

if grep -q "optional_identity_provider" "$TMP_DIR/envoy-full.yaml" && grep -q "/api/v1/edge/flags" "$TMP_DIR/envoy-full.yaml"; then
  ok "Optional JWT route for GET /api/v1/edge/flags is present"
else
  bad "Optional JWT route for GET /api/v1/edge/flags is missing"
fi

if grep -q "/api/v1/edge/waiting-room" "$TMP_DIR/envoy-full.yaml" && grep -q "X-Turnstile-Token" "$TMP_DIR/envoy-full.yaml"; then
  ok "Waiting room route and X-Turnstile-Token CORS header are present"
else
  bad "Waiting room route or X-Turnstile-Token CORS header is missing"
fi

if grep -q "/api/v1/edge/turnstile/challenge" "$TMP_DIR/envoy-full.yaml"; then
  ok "Hosted Turnstile challenge route is present"
else
  bad "Hosted Turnstile challenge route is missing"
fi

if grep -q "prefix: /assets/" "$TMP_DIR/envoy-full.yaml" && grep -q "prefix: /map/" "$TMP_DIR/envoy-full.yaml"; then
  ok "Backoffice static asset routes (/assets/ and /map/) are present"
else
  bad "Backoffice static asset routes (/assets/ or /map/) are missing"
fi

if grep -q "cluster: seller_app" "$TMP_DIR/envoy-full.yaml" && grep -q "host_rewrite_literal: kinetix-seller-web:8080" "$TMP_DIR/envoy-full.yaml"; then
  ok "Seller app routes (/assets/ and / -> seller_app) are present"
else
  bad "Seller app routes (/assets/ or / -> seller_app) are missing"
fi

if grep -q "upgrade_type: websocket" "$TMP_DIR/envoy-full.yaml"; then
  ok "WebSocket upgrade configs are present"
else
  bad "WebSocket upgrade configs are missing"
fi

if grep -q "cluster: communication_service" "$TMP_DIR/envoy-full.yaml" \
  && grep -q "/api/v1/conversations" "$TMP_DIR/envoy-full.yaml" \
  && grep -q "/api/v1/calls/ice-servers" "$TMP_DIR/envoy-full.yaml" \
  && grep -q "/api/v1/calls/" "$TMP_DIR/envoy-full.yaml"; then
  ok "Communication chat and voice-call routes (/api/v1/conversations, /api/v1/calls/* -> communication_service) are present"
else
  bad "Communication chat or voice-call routes are missing"
fi

echo "==> Asserting post-quantum hybrid TLS parameters..."
curve_pattern() {
  printf '^[[:space:]]*-[[:space:]]*["'"'"']?%s["'"'"']?[[:space:]]*$' "$1"
}

if grep -qE '^[[:space:]]*tls_minimum_protocol_version:[[:space:]]*"?TLSv1_2"?[[:space:]]*$' "$TMP_DIR/envoy-full.yaml" \
  && grep -qE '^[[:space:]]*tls_maximum_protocol_version:[[:space:]]*"?TLSv1_3"?[[:space:]]*$' "$TMP_DIR/envoy-full.yaml"; then
  ok "TLS protocol range is TLSv1_2 to TLSv1_3"
else
  bad "TLS protocol range TLSv1_2 to TLSv1_3 is missing"
fi

for curve in X25519MLKEM768 X25519 P-256 P-384; do
  if grep -qE "$(curve_pattern "$curve")" "$TMP_DIR/envoy-full.yaml"; then
    ok "ECDH curve '$curve' is configured"
  else
    bad "ECDH curve '$curve' is missing"
  fi
done

tls_contexts="$(grep -c 'DownstreamTlsContext' "$TMP_DIR/envoy-full.yaml" || true)"
hybrid_contexts="$(grep -cE "$(curve_pattern X25519MLKEM768)" "$TMP_DIR/envoy-full.yaml" || true)"
if [ "$tls_contexts" -gt 0 ] && [ "$tls_contexts" -eq "$hybrid_contexts" ]; then
  ok "Every one of the $tls_contexts downstream TLS contexts offers X25519MLKEM768"
else
  bad "$hybrid_contexts of $tls_contexts downstream TLS contexts offer X25519MLKEM768"
fi

if grep -q "check_switch_protocol_websocket_handshake" "$TMP_DIR/envoy-full.yaml"; then
  bad "Removed runtime flag check_switch_protocol_websocket_handshake is still rendered"
else
  ok "Removed runtime flag check_switch_protocol_websocket_handshake is absent"
fi

echo "==> Asserting Envoy overload_manager and downstream connection limits..."
if grep -q "^overload_manager:" "$TMP_DIR/envoy-full.yaml" \
  && grep -q "envoy.resource_monitors.fixed_heap" "$TMP_DIR/envoy-full.yaml" \
  && grep -q "max_heap_size_bytes: 805306368" "$TMP_DIR/envoy-full.yaml"; then
  ok "Overload manager fixed_heap monitor defaults to 768 MiB (805306368 bytes)"
else
  bad "Overload manager fixed_heap monitor is missing or misconfigured"
fi

if grep -q "envoy.resource_monitors.global_downstream_max_connections" "$TMP_DIR/envoy-full.yaml" \
  && grep -q "max_active_downstream_connections: 8000" "$TMP_DIR/envoy-full.yaml"; then
  ok "Global downstream max connections monitor defaults to 8000"
else
  bad "Global downstream max connections monitor is missing or misconfigured"
fi

for action in shrink_heap disable_http_keepalive stop_accepting_requests stop_accepting_connections; do
  if grep -q "envoy.overload_actions.$action" "$TMP_DIR/envoy-full.yaml"; then
    ok "Overload action 'envoy.overload_actions.$action' is configured"
  else
    bad "Overload action 'envoy.overload_actions.$action' is missing"
  fi
done

if grep -A 3 "name: status_http" "$TMP_DIR/envoy-full.yaml" | grep -q "ignore_global_conn_limit: true"; then
  ok "Status listener ignores global connection limit so health/metrics survive overload"
else
  bad "Status listener does not set ignore_global_conn_limit: true"
fi

"$PKL_BIN" eval \
  -p identityJwtPublicKey="$(cat "$TMP_DIR/jwt-public.pem")" \
  -p jwtIssuer="https://identity.ci.invalid" \
  -p corsOrigins="" \
  -p staffRanges="10.8.0.0/24" \
  -p publicApiHost="$API_HOST" \
  -p backofficeHost="$BACKOFFICE_HOST" \
  -p sellerHost="$SELLER_HOST" \
  -p backofficeOnionHost="$ONION_HOST" \
  -p backofficeOnionTlsCertFile="$TMP_DIR/onion.pem" \
  -p backofficeOnionTlsKeyFile="$TMP_DIR/onion.key" \
  -p backofficeTlsCertFile="$TMP_DIR/backoffice.pem" \
  -p backofficeTlsKeyFile="$TMP_DIR/backoffice.key" \
  -p maxHeapMiB="512" \
  -p maxDownstreamConnections="4000" \
  -f yaml \
  -o "$TMP_DIR/envoy-custom-overload.yaml" \
  "$HERE/config/envoy.pkl"
if grep -q "max_heap_size_bytes: 536870912" "$TMP_DIR/envoy-custom-overload.yaml" \
  && grep -q "max_active_downstream_connections: 4000" "$TMP_DIR/envoy-custom-overload.yaml"; then
  ok "Custom maxHeapMiB and maxDownstreamConnections overrides render accurately"
else
  bad "Custom overload_manager overrides did not render expected values"
fi

echo "==> Asserting per-cluster circuit breakers and connect timeouts..."
cluster_count="${#expected_clusters[@]}"
breaker_count="$(grep -c '^[[:space:]]*circuit_breakers:' "$TMP_DIR/envoy-full.yaml" || true)"
track_count="$(grep -c '^[[:space:]]*track_remaining: true' "$TMP_DIR/envoy-full.yaml" || true)"
if [ "$breaker_count" -eq "$cluster_count" ] && [ "$track_count" -eq "$cluster_count" ]; then
  ok "Every one of the $cluster_count clusters sets explicit circuit_breakers with track_remaining: true"
else
  bad "Expected $cluster_count clusters with circuit_breakers/track_remaining, found $breaker_count/$track_count"
fi

assert_cluster_breaker() {
  local name="$1" timeout="$2" max_conn="$3" max_pend="$4" max_req="$5" max_ret="$6"
  local block
  block="$(awk -v c="$name" '
    /^  clusters:$/ { in_clusters=1; next }
    in_clusters && /^[^ ]/ { exit }
    in_clusters && /^  - / {
      if (buf ~ ("(^|\n)    name: " c "(\n|$)")) { print buf; exit }
      buf = $0 "\n"
      next
    }
    in_clusters { buf = buf $0 "\n" }
    END { if (buf ~ ("(^|\n)    name: " c "(\n|$)")) print buf }
  ' "$TMP_DIR/envoy-full.yaml")"
  if echo "$block" | grep -A 1 "connect_timeout:" | grep -q "seconds: $timeout" \
    && echo "$block" | grep -q "max_connections: $max_conn" \
    && echo "$block" | grep -q "max_pending_requests: $max_pend" \
    && echo "$block" | grep -q "max_requests: $max_req" \
    && echo "$block" | grep -q "max_retries: $max_ret"; then
    ok "Cluster '$name' breaker (${max_conn}/${max_pend}/${max_req}, retries=${max_ret}, connect=${timeout}s)"
  else
    bad "Cluster '$name' circuit_breakers or connect_timeout mismatch"
  fi
}

assert_cluster_breaker "envoy_admin" 1 32 16 32 0
assert_cluster_breaker "edge_service" 2 2048 512 2048 3
assert_cluster_breaker "seller_app" 2 256 128 256 3
assert_cluster_breaker "catalog_service" 2 128 64 128 3
assert_cluster_breaker "review_service" 2 64 32 64 3
assert_cluster_breaker "identity_service" 2 512 256 512 3
assert_cluster_breaker "search_service" 2 512 256 512 3
assert_cluster_breaker "pricing_service" 2 512 256 512 3
assert_cluster_breaker "order_service" 2 512 256 512 3
assert_cluster_breaker "payment_service" 2 256 128 256 3
assert_cluster_breaker "communication_service" 2 128 64 128 3
assert_cluster_breaker "matching_merchant_socket" 2 1024 128 1024 3
assert_cluster_breaker "order_service_canary" 2 512 256 512 3
assert_cluster_breaker "payment_service_canary" 2 256 128 256 3
assert_cluster_breaker "identity_service_canary" 2 512 256 512 3

if awk '/connect_timeout:/ { getline; if ($0 ~ /seconds: 5/) exit 1 }' "$TMP_DIR/envoy-full.yaml"; then
  ok "No cluster uses legacy 5s connect_timeout"
else
  bad "Found a cluster still using 5s connect_timeout"
fi

echo "==> Validating configuration with Envoy v1.40.2..."
chmod -R a+rX "$TMP_DIR"
if command -v envoy >/dev/null 2>&1; then
  if envoy_out=$(envoy --mode validate -c "$TMP_DIR/envoy-full.yaml" 2>&1); then
    ok "Envoy binary validated envoy.yaml successfully"
  else
    bad "Envoy binary validation failed: $envoy_out"
  fi
elif command -v docker >/dev/null 2>&1; then
  if docker_out=$(docker run --rm \
    -u 0:0 \
    -v "$TMP_DIR/envoy-full.yaml:/etc/envoy/envoy.yaml:ro" \
    -v "$TMP_DIR/gateway-tls.crt:/etc/kinetix/tls/tls.crt:ro" \
    -v "$TMP_DIR/gateway-tls.key:/etc/kinetix/tls/tls.key:ro" \
    "$ENVOY_IMAGE" envoy --mode validate -c /etc/envoy/envoy.yaml 2>&1); then
    ok "Envoy v1.40.2 container validated envoy.yaml successfully"
  else
    bad "Envoy container validation failed:"
    printf '%s\n' "$docker_out" >&2
  fi
else
  echo "Warning: neither envoy nor docker found; skipping formal validation" >&2
fi

echo "==> Testing negative assertions (refusals)..."
refuses() {
  local desc="$1"; shift
  if "$PKL_BIN" eval \
    -p identityJwtPublicKey="$(cat "$TMP_DIR/jwt-public.pem")" \
    -p jwtIssuer="https://identity.ci.invalid" \
    -p corsOrigins="" \
    -p publicApiHost="$API_HOST" \
    -p backofficeOnionTlsCertFile="$TMP_DIR/onion.pem" \
    -p backofficeOnionTlsKeyFile="$TMP_DIR/onion.key" \
    -p backofficeTlsCertFile="$TMP_DIR/backoffice.pem" \
    -p backofficeTlsKeyFile="$TMP_DIR/backoffice.key" \
    "$@" \
    -f yaml \
    -o /dev/null \
    "$HERE/config/envoy.pkl" >/dev/null 2>&1; then
    bad "Refusal test failed: accepted invalid configuration ($desc)"
  else
    ok "Refusal test passed: rejected ($desc)"
  fi
}

refuses "missing staffRanges" \
  -p backofficeHost="$BACKOFFICE_HOST" \
  -p sellerHost="$SELLER_HOST" \
  -p backofficeOnionHost="$ONION_HOST"

refuses "duplicate hostnames (publicApiHost == backofficeHost)" \
  -p staffRanges="10.8.0.0/24" \
  -p backofficeHost="$API_HOST" \
  -p sellerHost="$SELLER_HOST" \
  -p backofficeOnionHost="$ONION_HOST"

refuses "invalid onion host (not .onion)" \
  -p staffRanges="10.8.0.0/24" \
  -p backofficeHost="$BACKOFFICE_HOST" \
  -p sellerHost="$SELLER_HOST" \
  -p backofficeOnionHost="invalid-onion-domain.com"

refuses "invalid canary host" \
  -p staffRanges="10.8.0.0/24" \
  -p backofficeHost="$BACKOFFICE_HOST" \
  -p sellerHost="$SELLER_HOST" \
  -p backofficeOnionHost="$ONION_HOST" \
  -p orderCanaryHost="http://kinetix-order-canary"

refuses "maxHeapMiB below minimum (32 MiB)" \
  -p staffRanges="10.8.0.0/24" \
  -p backofficeHost="$BACKOFFICE_HOST" \
  -p sellerHost="$SELLER_HOST" \
  -p backofficeOnionHost="$ONION_HOST" \
  -p maxHeapMiB="32"

refuses "non-numeric maxHeapMiB" \
  -p staffRanges="10.8.0.0/24" \
  -p backofficeHost="$BACKOFFICE_HOST" \
  -p sellerHost="$SELLER_HOST" \
  -p backofficeOnionHost="$ONION_HOST" \
  -p maxHeapMiB="768m"

refuses "maxDownstreamConnections below minimum (50)" \
  -p staffRanges="10.8.0.0/24" \
  -p backofficeHost="$BACKOFFICE_HOST" \
  -p sellerHost="$SELLER_HOST" \
  -p backofficeOnionHost="$ONION_HOST" \
  -p maxDownstreamConnections="50"

refuses "non-numeric maxDownstreamConnections" \
  -p staffRanges="10.8.0.0/24" \
  -p backofficeHost="$BACKOFFICE_HOST" \
  -p sellerHost="$SELLER_HOST" \
  -p backofficeOnionHost="$ONION_HOST" \
  -p maxDownstreamConnections="unlimited"

echo ""
echo "Summary: $pass passed, $fail failed."
if [ "$fail" -gt 0 ]; then
  exit 1
fi
