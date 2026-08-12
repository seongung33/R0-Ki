#!/usr/bin/env bash
set -euo pipefail

repository_root="${CI_PROJECT_DIR:-$(pwd)}"
site_template="${repository_root}/infra/nginx/aiot.conf.template"
http_snippet="${repository_root}/infra/nginx/aiot-http.conf"
test_root="$(mktemp -d /tmp/aiot-nginx-test.XXXXXX)"
container_name="aiot-nginx-test-${CI_PIPELINE_ID:-local}-${CI_JOB_ID:-$$}"

cleanup() {
  docker rm -f "${container_name}" >/dev/null 2>&1 || true
  find "${test_root}" -depth -delete 2>/dev/null || true
}
trap cleanup EXIT
trap 'docker logs "${container_name}" >&2 2>/dev/null || true' ERR

for command_name in curl docker openssl; do
  command -v "${command_name}" >/dev/null || {
    echo "${command_name} is required for the Nginx configuration test" >&2
    exit 1
  }
done

test -r "${site_template}"
test -r "${http_snippet}"

mkdir -p \
  "${test_root}/conf.d" \
  "${test_root}/sites-enabled" \
  "${test_root}/upstream/assets"
chmod 0755 \
  "${test_root}" \
  "${test_root}/conf.d" \
  "${test_root}/sites-enabled" \
  "${test_root}/upstream" \
  "${test_root}/upstream/assets"

openssl req -x509 -nodes -newkey rsa:2048 -days 1 \
  -subj /CN=test.local \
  -keyout "${test_root}/privkey.pem" \
  -out "${test_root}/fullchain.pem" >/dev/null 2>&1

sed \
  -e 's|__APP_DOMAIN__|test.local|g' \
  -e 's|__TLS_CERTIFICATE__|/test/fullchain.pem|g' \
  -e 's|__TLS_PRIVATE_KEY__|/test/privkey.pem|g' \
  "${site_template}" >"${test_root}/sites-enabled/aiot"
cp "${http_snippet}" "${test_root}/conf.d/aiot-http.conf"

cat >"${test_root}/nginx.conf" <<'EOF'
pid /tmp/aiot-nginx-test.pid;
error_log /dev/stderr notice;

events {}

http {
    include /etc/nginx/mime.types;
    default_type application/octet-stream;

    include /test/conf.d/*.conf;
    include /test/sites-enabled/*;

    server {
        listen 3000;
        server_name frontend;
        root /test/upstream;
        index index.html;

        location / {
            try_files $uri $uri/ /index.html;
        }
    }

    server {
        listen 8080;
        server_name backend;
        root /test/upstream;

        location / {
            try_files /api.json =404;
        }
    }

    server {
        listen 19001;
        server_name stream;
        default_type multipart/x-mixed-replace;
        return 200 "test-frame";
    }

    server {
        listen 19002;
        server_name mapping-stream;
        default_type multipart/x-mixed-replace;
        return 200 "test-mapping-frame";
    }
}
EOF

{
  printf '<!doctype html><html><body>'
  for _ in $(seq 1 200); do
    printf 'SPA fallback content '
  done
  printf '</body></html>\n'
} >"${test_root}/upstream/index.html"

for _ in $(seq 1 300); do
  printf 'const repeatedValue = "compressible-static-content";\n'
done >"${test_root}/upstream/assets/app-AbCdEf12.js"
cp "${test_root}/upstream/assets/app-AbCdEf12.js" \
  "${test_root}/upstream/assets/plain.js"

for _ in $(seq 1 300); do
  printf '.example { color: #123456; padding: 1rem; }\n'
done >"${test_root}/upstream/assets/app-AbCdEf12.css"

{
  printf '{"payload":"'
  for _ in $(seq 1 300); do
    printf 'dynamic-api-content'
  done
  printf '"}\n'
} >"${test_root}/upstream/api.json"
printf 'not-a-real-png' >"${test_root}/upstream/favicon2.png"

docker run --rm \
  -v "${test_root}:/test:ro" \
  nginx:1.24-alpine \
  nginx -t -c /test/nginx.conf

docker run --rm -d \
  --name "${container_name}" \
  -p 127.0.0.1::443 \
  -v "${test_root}:/test:ro" \
  nginx:1.24-alpine \
  nginx -c /test/nginx.conf -g 'daemon off;' >/dev/null

for _ in $(seq 1 30); do
  published_port="$(docker port "${container_name}" 443/tcp 2>/dev/null | sed -n 's/.*://p' | head -n 1)"
  if [ -n "${published_port}" ] && \
     curl --silent --show-error --fail --insecure --noproxy '*' \
       --resolve "test.local:${published_port}:127.0.0.1" \
       "https://test.local:${published_port}/infra-health" >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done

test -n "${published_port:-}"
base_url="https://test.local:${published_port}"
curl_common=(
  --silent
  --show-error
  --insecure
  --noproxy '*'
  --resolve "test.local:${published_port}:127.0.0.1"
)

request_headers() {
  local path="$1"
  local name="$2"
  shift 2
  curl "${curl_common[@]}" "$@" \
    -D "${test_root}/${name}.headers" \
    -o "${test_root}/${name}.body" \
    "${base_url}${path}"
}

has_header() {
  local name="$1"
  local pattern="$2"
  if ! grep -Eiq "${pattern}" "${test_root}/${name}.headers"; then
    echo "Expected header pattern '${pattern}' for ${name}" >&2
    sed -n '1,30p' "${test_root}/${name}.headers" >&2
    return 1
  fi
}

lacks_header() {
  local name="$1"
  local pattern="$2"
  if grep -Eiq "${pattern}" "${test_root}/${name}.headers"; then
    echo "Unexpected header pattern '${pattern}' for ${name}" >&2
    sed -n '1,30p' "${test_root}/${name}.headers" >&2
    return 1
  fi
}

echo | openssl s_client \
  -connect "127.0.0.1:${published_port}" \
  -servername test.local \
  -alpn h2 2>/dev/null | grep -Fq 'ALPN protocol: h2'

request_headers /assets/app-AbCdEf12.js hashed_js \
  -H 'Accept-Encoding: gzip' \
  -H 'Authorization: Bearer TEST_AUTH_MUST_NOT_APPEAR'
has_header hashed_js '^Content-Type:[[:space:]]*application/javascript'
has_header hashed_js '^Content-Encoding:[[:space:]]*gzip'
has_header hashed_js '^Vary:[[:space:]]*Accept-Encoding'
has_header hashed_js '^Cache-Control:[[:space:]]*public, max-age=31536000, immutable'

request_headers /assets/app-AbCdEf12.css hashed_css -H 'Accept-Encoding: gzip'
has_header hashed_css '^Content-Type:[[:space:]]*text/css'
has_header hashed_css '^Content-Encoding:[[:space:]]*gzip'
has_header hashed_css '^Vary:[[:space:]]*Accept-Encoding'
has_header hashed_css '^Cache-Control:[[:space:]]*public, max-age=31536000, immutable'

request_headers /assets/plain.js plain_asset -H 'Accept-Encoding: gzip'
has_header plain_asset '^Cache-Control:[[:space:]]*no-cache'
lacks_header plain_asset 'immutable'

request_headers /assets/missing-AbCdEf12.js missing_asset -H 'Accept-Encoding: gzip'
has_header missing_asset '^Content-Type:[[:space:]]*text/html'
has_header missing_asset '^Cache-Control:[[:space:]]*no-cache'
lacks_header missing_asset 'immutable'

request_headers /app spa_fallback
has_header spa_fallback '^Content-Type:[[:space:]]*text/html'
has_header spa_fallback '^Cache-Control:[[:space:]]*no-cache'
lacks_header spa_fallback 'immutable'

request_headers /favicon2.png favicon -H 'Accept-Encoding: gzip'
has_header favicon '^Cache-Control:[[:space:]]*public, max-age=3600'
lacks_header favicon 'immutable'
lacks_header favicon '^Content-Encoding:'

request_headers /api/test api -H 'Accept-Encoding: gzip'
lacks_header api '^Content-Encoding:'
lacks_header api '^Cache-Control:[[:space:]]*public'

request_headers /api/robots/location/events sse -H 'Accept-Encoding: gzip'
has_header sse '^X-Accel-Buffering:[[:space:]]*no'
lacks_header sse '^Content-Encoding:'
lacks_header sse '^Cache-Control:[[:space:]]*public'

request_headers /live/robots/17/stream.mjpg mjpeg \
  -H 'Accept-Encoding: gzip' \
  -H 'X-Stream-Token: test-token'
has_header mjpeg '^Cache-Control:[[:space:]]*no-store'
lacks_header mjpeg '^Content-Encoding:'

request_headers /live/robots/16/stream.mjpg legacy_mjpeg \
  -H 'Accept-Encoding: gzip' \
  -H 'X-Stream-Token: test-token'
has_header legacy_mjpeg '^Cache-Control:[[:space:]]*no-store'
lacks_header legacy_mjpeg '^Content-Encoding:'

request_headers /live/mapping/robots/17/stream.mjpg mapping_mjpeg \
  -H 'Accept-Encoding: gzip' \
  -H 'X-Stream-Token: test-token'
has_header mapping_mjpeg '^Cache-Control:[[:space:]]*no-store'
lacks_header mapping_mjpeg '^Content-Encoding:'

request_headers '/assets/app-AbCdEf12.js?access_token=TEST_QUERY_MUST_NOT_APPEAR' logged_asset \
  -H 'Accept-Encoding: gzip'

access_log="$(docker exec "${container_name}" cat /var/log/nginx/aiot_access.log)"
printf '%s\n' "${access_log}" | grep -Fq '"request_time":'
printf '%s\n' "${access_log}" | grep -Fq '"upstream_time":'
printf '%s\n' "${access_log}" | grep -Fq '"protocol":"HTTP/2.0"'
printf '%s\n' "${access_log}" | grep -Eq '"gzip_ratio":"[0-9]'
printf '%s\n' "${access_log}" | grep -Fq '"status":200'
! printf '%s\n' "${access_log}" | grep -Fq 'TEST_QUERY_MUST_NOT_APPEAR'
! printf '%s\n' "${access_log}" | grep -Fq 'TEST_AUTH_MUST_NOT_APPEAR'

echo "Nginx HTTP/2, compression, cache, exclusion, and log tests passed"
