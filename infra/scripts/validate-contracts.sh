#!/usr/bin/env bash
set -euo pipefail

errors=0

fail() {
  echo "contract error: $*" >&2
  errors=$((errors + 1))
}

if [ -f frontend/package.json ]; then
  [ -f frontend/package-lock.json ] || fail "frontend/package-lock.json is required"
  [ -f frontend/Dockerfile ] || fail "frontend/Dockerfile is required"
  [ -f frontend/.dockerignore ] || fail "frontend/.dockerignore is required"
  [ -f frontend/nginx.conf ] || fail "frontend/nginx.conf is required"
  node -e '
    const pkg = require("./frontend/package.json");
    if (!pkg.scripts || !pkg.scripts.build) {
      throw new Error("frontend package.json must define scripts.build");
    }
  ' || fail "frontend build script is invalid"
fi

if [ -f backend/build.gradle ] || [ -f backend/build.gradle.kts ]; then
  [ -f backend/gradlew ] || fail "backend/gradlew is required"
  [ -f backend/Dockerfile ] || fail "backend/Dockerfile is required"
  [ -f backend/.dockerignore ] || fail "backend/.dockerignore is required"
fi

if find ai -type f -name '*.py' -print -quit 2>/dev/null | grep -q .; then
  if [ ! -f ai/requirements.txt ] && [ ! -f ai/pyproject.toml ]; then
    fail "ai/requirements.txt or ai/pyproject.toml is required when AI code exists"
  fi
fi

if find robot -type f -name '*.py' -print -quit 2>/dev/null | grep -q .; then
  if [ ! -f robot/requirements.txt ] && [ ! -f robot/pyproject.toml ] && \
     [ ! -f robot/package.xml ]; then
    fail "robot dependency or ROS package manifest is required when robot code exists"
  fi
fi

for required_file in \
  infra/nginx/aiot-http.conf \
  infra/scripts/test-nginx-config.sh \
  infra/smoke/compose.smoke.yaml \
  infra/smoke/frontend/Dockerfile \
  infra/smoke/frontend/package.json \
  infra/smoke/frontend/package-lock.json \
  infra/smoke/backend/Dockerfile \
  infra/smoke/backend/Dockerfile.deploy \
  infra/smoke/backend/deploy-nginx.conf \
  infra/smoke/backend/build.gradle; do
  [ -f "${required_file}" ] || fail "${required_file} is required"
done

nginx_template=infra/nginx/aiot.conf.template
grep -Fq 'listen 443 ssl http2;' "${nginx_template}" || \
  fail "${nginx_template} must enable HTTP/2 with Nginx 1.24 syntax"
grep -Fq 'listen [::]:443 ssl http2;' "${nginx_template}" || \
  fail "${nginx_template} must enable IPv6 HTTP/2 with Nginx 1.24 syntax"
if grep -Fq 'http2 on;' "${nginx_template}"; then
  fail "${nginx_template} must not use the Nginx 1.25.1 http2 syntax"
fi

for required_asset_directive in \
  'location ^~ /assets/ {' \
  'gzip_vary on;' \
  'add_header Cache-Control $aiot_asset_cache_control always;'; do
  grep -Fq "${required_asset_directive}" "${nginx_template}" || \
    fail "${nginx_template} must configure ${required_asset_directive}"
done

for required_route in \
  'location = /api/internal/stream-sessions/validate {' \
  'location = /live/robots/16/stream.mjpg {' \
  'location = /live/robots/17/stream.mjpg {' \
  'location ~ ^/live/mapping/robots/(?<mapping_stream_robot_id>[0-9]+)/stream\.mjpg$ {' \
  'location = /_live_mapping_stream_auth {' \
  'location = /_live_robot_stream_auth {' \
  'location = /swagger-ui.html {' \
  'location ^~ /swagger-ui/ {' \
  'location = /v3/api-docs {' \
  'location ^~ /v3/api-docs/ {'; do
  grep -Fq "${required_route}" "${nginx_template}" || \
    fail "${nginx_template} must proxy ${required_route}"
done

sse_route='location ~ ^/api/(?:robots/(?:location/events|obstacle-events)|events/subscribe/(?:emergency|general)|map/mapping-sessions/[0-9]+/events)$ {'
for nginx_config in \
  infra/nginx/aiot.conf.template \
  infra/integration/nginx.conf; do
  grep -Fq "${sse_route}" "${nginx_config}" || \
    fail "${nginx_config} must route every latency-sensitive SSE endpoint"
  for required_sse_directive in \
    'proxy_buffering off;' \
    'proxy_cache off;' \
    'proxy_set_header Connection "";' \
    'proxy_read_timeout 30m;' \
    'gzip off;'; do
    grep -Fq "${required_sse_directive}" "${nginx_config}" || \
      fail "${nginx_config} SSE route must set ${required_sse_directive}"
  done
done

if [ "${errors}" -ne 0 ]; then
  echo "${errors} component contract error(s) found" >&2
  exit 1
fi

echo "Component contracts validated"
