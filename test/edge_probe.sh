#!/usr/bin/env bash
set -euo pipefail

IMAGE="${1:?usage: test/edge_probe.sh <gateway image>}"
ECHO_IMAGE="${ECHO_IMAGE:-openresty/openresty:1.31.1.1-5-alpine@sha256:646cdd1451ea0d465ee4a5aa42f146228f04101e318ede576f9f08a78d10423d}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUN="kxprobe-$$"
STAFF_PREFIX="${EDGE_PROBE_STAFF_PREFIX:-10.231.10}"
OUTSIDE_PREFIX="${EDGE_PROBE_OUTSIDE_PREFIX:-10.231.20}"
INTERNAL_PREFIX="${EDGE_PROBE_INTERNAL_PREFIX:-10.231.40}"
API_HOST="api.probe.invalid"
BACKOFFICE_NAME="backoffice.probe.invalid"
SELLER_NAME="seller.probe.invalid"
ONION_NAME="kinetixgatewayprobeabcdefghijklmnopqrstuvwxyz234567abcde.onion"
STORAGE_HOST="storage.probe.invalid"
INTERNAL_HOST="kinetix-api-gateway"
ISSUER="https://identity.probe.invalid"
BROWSER_ORIGIN="https://backoffice.probe.invalid"
PROBE_IMAGE="$RUN-client"
UPSTREAMS=(
  kinetix-identity-service
  kinetix-catalog-service
  kinetix-search-service
  kinetix-warehouse-service
  kinetix-matching-service
  kinetix-pricing-service
  kinetix-order-service
  kinetix-review-service
  kinetix-payment-service
  kinetix-notary-service
  kinetix-seal-service
  kinetix-quantum-service
  kinetix-notification-service
  kinetix-object-store
  kinetix-edge-service
  kinetix-backoffice
  kinetix-seller-web
  kinetix-order-canary
  kinetix-payment-canary
  kinetix-identity-canary
)
UPSTREAM_PORTS="0.0.0.0:5000, 0.0.0.0:8000, 0.0.0.0:8088, 0.0.0.0:3000, 0.0.0.0:4000, 0.0.0.0:6000"
UPSTREAM_PORTS="$UPSTREAM_PORTS, 0.0.0.0:8001, 0.0.0.0:8002, 0.0.0.0:8003, 0.0.0.0:8010, 0.0.0.0:8004"
UPSTREAM_PORTS="$UPSTREAM_PORTS, 0.0.0.0:8012, 0.0.0.0:8016, 0.0.0.0:9000, 0.0.0.0:8080"
UPSTREAM_PORTS="$UPSTREAM_PORTS, 0.0.0.0:15000, 0.0.0.0:18001, 0.0.0.0:18003"

work="$(mktemp -d)"
chmod 0755 "$work"

cleanup() {
  docker rm -f "$RUN-gateway" "$RUN-echo" "$RUN-refused" >/dev/null 2>&1 || true
  docker network rm "$RUN-staff" "$RUN-outside" "$RUN-internal" >/dev/null 2>&1 || true
  docker volume rm "$RUN-tls" >/dev/null 2>&1 || true
  docker image rm "$PROBE_IMAGE" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

docker build -q -t "$PROBE_IMAGE" - >/dev/null <<'DOCKERFILE'
FROM alpine:3.22.2@sha256:4b7ce07002c69e8f3d704a9c5d6fd3053be500b7f1c69fc0d80990c2ad8dd412
RUN apk add --no-cache curl jq openssl
DOCKERFILE

cp \
  "$HERE/edge_probe/echo.conf" \
  "$HERE/edge_probe/material.sh" \
  "$HERE/edge_probe/checks.sh" \
  "$work/"
chmod 0644 "$work/echo.conf"
docker run --rm \
  --user "$(id -u):$(id -g)" \
  -v "$work:/work" \
  -e API_HOST="$API_HOST" \
  -e BACKOFFICE_NAME="$BACKOFFICE_NAME" \
  -e SELLER_NAME="$SELLER_NAME" \
  -e STORAGE_HOST="$STORAGE_HOST" \
  -e ONION_NAME="$ONION_NAME" \
  -e ISSUER="$ISSUER" \
  "$PROBE_IMAGE" sh /work/material.sh

jwt_key="$(base64 < "$work/jwt-public.pem" | tr -d '\n')"
tls_cert="$(base64 < "$work/tls.pem" | tr -d '\n')"
tls_key="$(base64 < "$work/tls.key" | tr -d '\n')"
onion_cert="$(base64 < "$work/onion.pem" | tr -d '\n')"
onion_key="$(base64 < "$work/onion.key" | tr -d '\n')"
onion_other_key="$(base64 < "$work/onion-other.key" | tr -d '\n')"
onion_key_line="$(sed -n 2p "$work/onion.key")"
onion_cert_line="$(sed -n 2p "$work/onion.pem")"
backoffice_cert="$(base64 < "$work/backoffice.pem" | tr -d '\n')"
backoffice_key="$(base64 < "$work/backoffice.key" | tr -d '\n')"
backoffice_other_key="$(base64 < "$work/backoffice-other.key" | tr -d '\n')"
backoffice_key_line="$(sed -n 2p "$work/backoffice.key")"
backoffice_cert_line="$(sed -n 2p "$work/backoffice.pem")"

failures=0

refuses_to_start() {
  local label="$1"
  local expected="$2"
  shift 2

  local output
  if output="$(docker run --name "$RUN-refused" \
    -e KINETIX_IDENTITY_JWT_PUBLIC_KEY_B64="$jwt_key" \
    -e KINETIX_JWT_ISSUER="$ISSUER" \
    -e KINETIX_GATEWAY_CORS_ORIGINS= \
    -e KINETIX_GATEWAY_TLS_CERT_B64="$tls_cert" \
    -e KINETIX_GATEWAY_TLS_KEY_B64="$tls_key" \
    -e KINETIX_BACKOFFICE_ONION_TLS_CERT_B64="$onion_cert" \
    -e KINETIX_BACKOFFICE_ONION_TLS_KEY_B64="$onion_key" \
    -e KINETIX_BACKOFFICE_TLS_CERT_B64="$backoffice_cert" \
    -e KINETIX_BACKOFFICE_TLS_KEY_B64="$backoffice_key" \
    "$@" \
    "$IMAGE" envoy --mode validate -c /var/lib/envoy/envoy.yaml 2>&1)"; then
    echo "  FAIL  the gateway started $label"
    failures=$((failures + 1))
  elif printf '%s' "$output" | grep -qF -e "$onion_key_line" -e "$onion_cert_line"; then
    echo "  FAIL  the gateway refused to start $label, and printed the onion's certificate or key"
    failures=$((failures + 1))
  elif printf '%s' "$output" | grep -qF -e "$backoffice_key_line" -e "$backoffice_cert_line"; then
    echo "  FAIL  the gateway refused to start $label, and printed the backoffice host's certificate or key"
    failures=$((failures + 1))
  elif printf '%s' "$output" | grep -q "$expected"; then
    echo "  ok    the gateway refuses to start $label"
  else
    echo "  FAIL  the gateway refused to start $label, but not for that reason: $(printf '%s' "$output" | tail -n 3)"
    failures=$((failures + 1))
  fi

  docker rm -f "$RUN-refused" >/dev/null 2>&1 || true
}

echo "── the gateway fails fast without its staff range and its hosts"
refuses_to_start "without a staff range" "KINETIX_GATEWAY_STAFF_RANGES is required" \
  -e KINETIX_PUBLIC_API_HOST="$API_HOST" \
  -e KINETIX_BACKOFFICE_HOST="$BACKOFFICE_NAME:8443" \
  -e KINETIX_SELLER_HOST="$SELLER_NAME" \
  -e KINETIX_BACKOFFICE_ONION_HOST="$ONION_NAME"
refuses_to_start "with a staff range of everyone" "Type constraint" \
  -e KINETIX_GATEWAY_STAFF_RANGES=0.0.0.0/0 \
  -e KINETIX_PUBLIC_API_HOST="$API_HOST" \
  -e KINETIX_BACKOFFICE_HOST="$BACKOFFICE_NAME:8443" \
  -e KINETIX_SELLER_HOST="$SELLER_NAME" \
  -e KINETIX_BACKOFFICE_ONION_HOST="$ONION_NAME"
refuses_to_start "without its public host" "KINETIX_PUBLIC_API_HOST is required" \
  -e KINETIX_GATEWAY_STAFF_RANGES="$STAFF_PREFIX.0/24" \
  -e KINETIX_BACKOFFICE_HOST="$BACKOFFICE_NAME:8443" \
  -e KINETIX_SELLER_HOST="$SELLER_NAME" \
  -e KINETIX_BACKOFFICE_ONION_HOST="$ONION_NAME"
refuses_to_start "without the backoffice host" "KINETIX_BACKOFFICE_HOST is required" \
  -e KINETIX_GATEWAY_STAFF_RANGES="$STAFF_PREFIX.0/24" \
  -e KINETIX_PUBLIC_API_HOST="$API_HOST" \
  -e KINETIX_SELLER_HOST="$SELLER_NAME" \
  -e KINETIX_BACKOFFICE_ONION_HOST="$ONION_NAME"
refuses_to_start "without the seller host" "KINETIX_SELLER_HOST is required" \
  -e KINETIX_GATEWAY_STAFF_RANGES="$STAFF_PREFIX.0/24" \
  -e KINETIX_PUBLIC_API_HOST="$API_HOST" \
  -e KINETIX_BACKOFFICE_HOST="$BACKOFFICE_NAME:8443" \
  -e KINETIX_BACKOFFICE_ONION_HOST="$ONION_NAME"
refuses_to_start "with the backoffice on the API's host" "must all differ" \
  -e KINETIX_GATEWAY_STAFF_RANGES="$STAFF_PREFIX.0/24" \
  -e KINETIX_PUBLIC_API_HOST="$API_HOST" \
  -e KINETIX_BACKOFFICE_HOST="$API_HOST:8443" \
  -e KINETIX_SELLER_HOST="$SELLER_NAME" \
  -e KINETIX_BACKOFFICE_ONION_HOST="$ONION_NAME"
refuses_to_start "without the onion address" "KINETIX_BACKOFFICE_ONION_HOST is required" \
  -e KINETIX_GATEWAY_STAFF_RANGES="$STAFF_PREFIX.0/24" \
  -e KINETIX_PUBLIC_API_HOST="$API_HOST" \
  -e KINETIX_BACKOFFICE_HOST="$BACKOFFICE_NAME:8443" \
  -e KINETIX_SELLER_HOST="$SELLER_NAME"
refuses_to_start "with an onion address that is not one" "Type constraint" \
  -e KINETIX_GATEWAY_STAFF_RANGES="$STAFF_PREFIX.0/24" \
  -e KINETIX_PUBLIC_API_HOST="$API_HOST" \
  -e KINETIX_BACKOFFICE_HOST="$BACKOFFICE_NAME:8443" \
  -e KINETIX_SELLER_HOST="$SELLER_NAME" \
  -e KINETIX_BACKOFFICE_ONION_HOST="http://$ONION_NAME"
refuses_to_start "with an address as the backoffice host" "Type constraint" \
  -e KINETIX_GATEWAY_STAFF_RANGES="$STAFF_PREFIX.0/24" \
  -e KINETIX_PUBLIC_API_HOST="$API_HOST" \
  -e KINETIX_BACKOFFICE_HOST="$STAFF_PREFIX.10:8443" \
  -e KINETIX_SELLER_HOST="$SELLER_NAME" \
  -e KINETIX_BACKOFFICE_ONION_HOST="$ONION_NAME"

hosts=(
  -e KINETIX_GATEWAY_STAFF_RANGES="$STAFF_PREFIX.0/24"
  -e KINETIX_PUBLIC_API_HOST="$API_HOST"
  -e KINETIX_BACKOFFICE_HOST="$BACKOFFICE_NAME:8443"
  -e KINETIX_SELLER_HOST="$SELLER_NAME"
  -e KINETIX_BACKOFFICE_ONION_HOST="$ONION_NAME"
)

echo "── the gateway fails fast without the onion's certificate, or with one that is not"
refuses_to_start "without the onion's certificate" "KINETIX_BACKOFFICE_ONION_TLS_CERT_B64 is required" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_ONION_TLS_CERT_B64=
refuses_to_start "without the onion's key" "KINETIX_BACKOFFICE_ONION_TLS_KEY_B64 is required" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_ONION_TLS_KEY_B64=
refuses_to_start "with the onion's key given as its certificate" "did not decode to a PEM certificate" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_ONION_TLS_CERT_B64="$onion_key"
refuses_to_start "with an onion certificate that is not base64" "did not decode to a PEM certificate" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_ONION_TLS_CERT_B64="not base64 at all"
refuses_to_start "with the onion's certificate given as its key" "did not decode to a PEM private key" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_ONION_TLS_KEY_B64="$onion_cert"
refuses_to_start "with a certificate for other hosts on the onion" "is not a certificate for KINETIX_BACKOFFICE_ONION_HOST" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_ONION_TLS_CERT_B64="$tls_cert" \
  -e KINETIX_BACKOFFICE_ONION_TLS_KEY_B64="$tls_key"
refuses_to_start "with a key that is not the onion certificate's" "certificate does not match key" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_ONION_TLS_KEY_B64="$onion_other_key"

echo "── the gateway fails fast without the backoffice host's certificate, or with one that is not"
refuses_to_start "without the backoffice host's certificate" "KINETIX_BACKOFFICE_TLS_CERT_B64 is required" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_TLS_CERT_B64=
refuses_to_start "without the backoffice host's key" "KINETIX_BACKOFFICE_TLS_KEY_B64 is required" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_TLS_KEY_B64=
refuses_to_start "with the backoffice host's key given as its certificate" "KINETIX_BACKOFFICE_TLS_CERT_B64 did not decode to a PEM certificate" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_TLS_CERT_B64="$backoffice_key"
refuses_to_start "with a backoffice certificate that is not base64" "KINETIX_BACKOFFICE_TLS_CERT_B64 did not decode to a PEM certificate" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_TLS_CERT_B64="not base64 at all"
refuses_to_start "with the backoffice host's certificate given as its key" "KINETIX_BACKOFFICE_TLS_KEY_B64 did not decode to a PEM private key" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_TLS_KEY_B64="$backoffice_cert"
refuses_to_start "with the onion's certificate on the backoffice host" "is not a certificate for KINETIX_BACKOFFICE_HOST" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_TLS_CERT_B64="$onion_cert" \
  -e KINETIX_BACKOFFICE_TLS_KEY_B64="$onion_key"
refuses_to_start "with the public certificate on the backoffice host" "is not a certificate for KINETIX_BACKOFFICE_HOST" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_TLS_CERT_B64="$tls_cert" \
  -e KINETIX_BACKOFFICE_TLS_KEY_B64="$tls_key"
refuses_to_start "with a backoffice host its certificate does not name" "is not a certificate for KINETIX_BACKOFFICE_HOST" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_HOST="other-$BACKOFFICE_NAME:8443"
refuses_to_start "with a key that is not the backoffice certificate's" "certificate does not match key" \
  "${hosts[@]}" \
  -e KINETIX_BACKOFFICE_TLS_KEY_B64="$backoffice_other_key"

docker network create --subnet "$STAFF_PREFIX.0/24" "$RUN-staff" >/dev/null
docker network create --subnet "$OUTSIDE_PREFIX.0/24" "$RUN-outside" >/dev/null
docker network create --subnet "$INTERNAL_PREFIX.0/24" "$RUN-internal" >/dev/null

aliases=()
for upstream in "${UPSTREAMS[@]}"; do
  aliases+=(--network-alias "$upstream")
done

docker run -d --name "$RUN-echo" \
  --network "$RUN-staff" \
  --ip "$STAFF_PREFIX.30" \
  "${aliases[@]}" \
  -v "$work/echo.conf:/etc/openresty/echo.conf:ro" \
  -v "$work/app:/srv:ro" \
  "$ECHO_IMAGE" /usr/local/openresty/bin/openresty -g 'daemon off;' -c /etc/openresty/echo.conf >/dev/null

docker run -d --name "$RUN-gateway" \
  --network "$RUN-staff" \
  --ip "$STAFF_PREFIX.10" \
  -e KINETIX_IDENTITY_JWT_PUBLIC_KEY_B64="$jwt_key" \
  -e KINETIX_JWT_ISSUER="$ISSUER" \
  -e KINETIX_GATEWAY_CORS_ORIGINS="$BROWSER_ORIGIN" \
  -e KINETIX_GATEWAY_STAFF_RANGES="$STAFF_PREFIX.0/24" \
  -e KINETIX_PUBLIC_API_HOST="$API_HOST" \
  -e KINETIX_BACKOFFICE_HOST="$BACKOFFICE_NAME:8443" \
  -e KINETIX_SELLER_HOST="$SELLER_NAME" \
  -e KINETIX_BACKOFFICE_ONION_HOST="$ONION_NAME" \
  -e KINETIX_STORAGE_HOST="$STORAGE_HOST" \
  -e KINETIX_ORDER_CANARY_HOST="kinetix-order-canary:18001" \
  -e KINETIX_PAYMENT_CANARY_HOST="kinetix-payment-canary:18003" \
  -e KINETIX_IDENTITY_CANARY_HOST="kinetix-identity-canary:15000" \
  -e KINETIX_GATEWAY_TLS_CERT_B64="$tls_cert" \
  -e KINETIX_GATEWAY_TLS_KEY_B64="$tls_key" \
  -e KINETIX_BACKOFFICE_ONION_TLS_CERT_B64="$onion_cert" \
  -e KINETIX_BACKOFFICE_ONION_TLS_KEY_B64="$onion_key" \
  -e KINETIX_BACKOFFICE_TLS_CERT_B64="$backoffice_cert" \
  -e KINETIX_BACKOFFICE_TLS_KEY_B64="$backoffice_key" \
  "$IMAGE" >/dev/null
docker network connect --ip "$OUTSIDE_PREFIX.10" "$RUN-outside" "$RUN-gateway"
docker network connect --ip "$INTERNAL_PREFIX.10" "$RUN-internal" "$RUN-gateway"

run_checks() {
  local side="$1"
  local group="$2"
  local host="$3"
  local prefix="$STAFF_PREFIX"

  case "$side" in
    outside) prefix="$OUTSIDE_PREFIX" ;;
    internal) prefix="$INTERNAL_PREFIX" ;;
  esac

  docker run --rm \
    --network "$RUN-$side" \
    --ip "$prefix.$host" \
    -v "$work:/work:ro" \
    -e API_HOST="$API_HOST" \
    -e PUBLIC_API_HOST="$API_HOST" \
    -e BACKOFFICE_NAME="$BACKOFFICE_NAME" \
    -e SELLER_NAME="$SELLER_NAME" \
    -e ONION_NAME="$ONION_NAME" \
    -e STORAGE_HOST="$STORAGE_HOST" \
    -e INTERNAL_HOST="$INTERNAL_HOST" \
    -e GATEWAY_ADDRESS="$prefix.10" \
    -e CLIENT_ADDRESS="$prefix.$host" \
    -e BROWSER_ORIGIN="$BROWSER_ORIGIN" \
    -e STAFF_ADDRESS="$STAFF_PREFIX.21" \
    -e EXPECTED_TWINS="${expected_twins:-0}" \
    "$PROBE_IMAGE" sh /work/checks.sh "$side" "$group"
}

probe() {
  run_checks "$@" || failures=$((failures + 1))
}

if ! run_checks staff wait 20; then
  echo "── echo upstream log (tail)"
  docker logs "$RUN-echo" 2>&1 | tail -n 20
  echo "── gateway log (tail)"
  docker logs "$RUN-gateway" 2>&1 | tail -n 20
  exit 1
fi

expected_twins="$(docker exec "$RUN-gateway" grep -c 'cluster:' /var/lib/envoy/envoy.yaml || true)"
leftovers="$(docker exec "$RUN-gateway" find /tmp -mindepth 1 -maxdepth 1 ! -name envoy-tls)"
if [ -z "$leftovers" ]; then
  echo "  ok    the entrypoint left no temporaries in /tmp (only the TLS directory it owns)"
else
  echo "  FAIL  the entrypoint left temporaries in /tmp: $leftovers"
  failures=$((failures + 1))
fi
if [ "${expected_twins:-0}" -eq 0 ]; then
  echo "  FAIL  the rendered config has no routed clusters"
  failures=$((failures + 1))
fi

for side in staff outside; do
  echo "── TLS, from the $side network"
  probe "$side" admin 21
  probe "$side" public 22
  probe "$side" edge 23
  probe "$side" browser 24
  probe "$side" misdirected 25
done

echo "── post-quantum hybrid TLS"
probe staff tls-pqc 21

echo "── TLS, from the internal network (outside the staff range)"
probe internal admin 21
probe internal misdirected 25

echo "── which routes answered the TLS listener"
probe staff metrics-tls 26

echo "── plaintext, from the internal network: the $expected_twins internal twins"
probe internal plaintext 22

echo "── the onion listener, from the internal network (outside the staff range, as the tor container is)"
probe internal onion 27

echo "── which routes answered the plaintext and onion listeners"
probe staff metrics-plaintext 26

echo "── TLS certificate and 0640 root:1001 key file with ENVOY_CONCURRENCY"
docker volume create "$RUN-tls" >/dev/null
docker run --rm \
  -v "$work:/work:ro" \
  -v "$RUN-tls:/tls" \
  "$PROBE_IMAGE" sh -c 'cp /work/tls.pem /tls/fullchain.pem && cp /work/tls.key /tls/privkey.pem && chmod 0644 /tls/fullchain.pem && chmod 0640 /tls/privkey.pem && chown 0:1001 /tls/privkey.pem'
if docker run --rm \
  -v "$RUN-tls:/etc/kinetix/tls:ro" \
  -e KINETIX_IDENTITY_JWT_PUBLIC_KEY_B64="$jwt_key" \
  -e KINETIX_JWT_ISSUER="$ISSUER" \
  -e KINETIX_GATEWAY_CORS_ORIGINS= \
  -e KINETIX_GATEWAY_STAFF_RANGES="$STAFF_PREFIX.0/24" \
  -e KINETIX_PUBLIC_API_HOST="$API_HOST" \
  -e KINETIX_BACKOFFICE_HOST="$BACKOFFICE_NAME:8443" \
  -e KINETIX_SELLER_HOST="$SELLER_NAME" \
  -e KINETIX_BACKOFFICE_ONION_HOST="$ONION_NAME" \
  -e KINETIX_STORAGE_HOST="$STORAGE_HOST" \
  -e KINETIX_ORDER_CANARY_HOST="kinetix-order-canary:18001" \
  -e KINETIX_PAYMENT_CANARY_HOST="kinetix-payment-canary:18003" \
  -e KINETIX_IDENTITY_CANARY_HOST="kinetix-identity-canary:15000" \
  -e KINETIX_GATEWAY_TLS_CERT_FILE=/etc/kinetix/tls/fullchain.pem \
  -e KINETIX_GATEWAY_TLS_KEY_FILE=/etc/kinetix/tls/privkey.pem \
  -e KINETIX_BACKOFFICE_ONION_TLS_CERT_B64="$onion_cert" \
  -e KINETIX_BACKOFFICE_ONION_TLS_KEY_B64="$onion_key" \
  -e KINETIX_BACKOFFICE_TLS_CERT_B64="$backoffice_cert" \
  -e KINETIX_BACKOFFICE_TLS_KEY_B64="$backoffice_key" \
  -e ENVOY_CONCURRENCY=2 \
  "$IMAGE" true >/dev/null 2>&1; then
  echo "  ok    the entrypoint validates with a 0640 root:1001 key file and ENVOY_CONCURRENCY"
else
  echo "  FAIL  the entrypoint failed with a 0640 root:1001 key file and ENVOY_CONCURRENCY"
  failures=$((failures + 1))
fi

if [ "$failures" -ne 0 ]; then
  echo "── gateway log (tail)"
  docker logs "$RUN-gateway" 2>&1 | tail -n 40
  echo "$failures probe group(s) failed"
  exit 1
fi

echo "every probe group passed"
