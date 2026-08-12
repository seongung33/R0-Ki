#!/usr/bin/env bash
set -euo pipefail

if [ "${EUID}" -ne 0 ]; then
  echo "install-nginx.sh must run as root" >&2
  exit 1
fi

template=/srv/aiot/config/nginx/aiot.conf.template
http_snippet=/srv/aiot/config/nginx/aiot-http.conf
target=/etc/nginx/sites-available/aiot
http_target=/etc/nginx/conf.d/aiot-http.conf
site_link=/etc/nginx/sites-enabled/aiot
backup_root=/srv/aiot/backups/nginx
domain=i15e103.p.ssafy.io
certificate=/etc/letsencrypt/live/p.ssafy.io/fullchain.pem
private_key=/etc/letsencrypt/live/p.ssafy.io/privkey.pem

test -r "${template}"
test -r "${http_snippet}"
test -r "${certificate}"
test -r "${private_key}"

rendered_site="$(mktemp /tmp/aiot-nginx-site.XXXXXX)"
backup_id="$(date -u +%Y%m%dT%H%M%SZ)-$$"
backup_dir="${backup_root}/${backup_id}"
target_existed=false
http_target_existed=false
site_link_existed=false
site_link_target=

cleanup() {
  rm -f "${rendered_site}"
}
trap cleanup EXIT

install -d -m 0750 "${backup_root}" "${backup_dir}"

sed \
  -e "s|__APP_DOMAIN__|${domain}|g" \
  -e "s|__TLS_CERTIFICATE__|${certificate}|g" \
  -e "s|__TLS_PRIVATE_KEY__|${private_key}|g" \
  "${template}" >"${rendered_site}"

if [ -e "${target}" ]; then
  cp -a "${target}" "${backup_dir}/site"
  target_existed=true
else
  : >"${backup_dir}/site.absent"
fi
if [ -e "${http_target}" ]; then
  cp -a "${http_target}" "${backup_dir}/http"
  http_target_existed=true
else
  : >"${backup_dir}/http.absent"
fi
if [ -L "${site_link}" ]; then
  site_link_target="$(readlink "${site_link}")"
  printf '%s\n' "${site_link_target}" >"${backup_dir}/site-link"
  site_link_existed=true
else
  : >"${backup_dir}/site-link.absent"
fi
chmod 0640 "${backup_dir}"/*

restore_previous_config() {
  if [ "${target_existed}" = true ]; then
    cp -a "${backup_dir}/site" "${target}"
  else
    rm -f "${target}"
  fi

  if [ "${http_target_existed}" = true ]; then
    cp -a "${backup_dir}/http" "${http_target}"
  else
    rm -f "${http_target}"
  fi

  if [ "${site_link_existed}" = true ]; then
    ln -sfn "${site_link_target}" "${site_link}"
  else
    rm -f "${site_link}"
  fi
}

install -m 0644 "${rendered_site}" "${target}"
install -m 0644 "${http_snippet}" "${http_target}"
ln -sfn "${target}" "${site_link}"

if ! nginx -t; then
  restore_previous_config
  nginx -t || true
  echo "Nginx validation failed; previous files restored" >&2
  exit 1
fi

if ! systemctl reload nginx; then
  restore_previous_config
  if nginx -t; then
    systemctl reload nginx || true
  fi
  echo "Nginx reload failed; previous files restored" >&2
  exit 1
fi

echo "Nginx AIoT site enabled; previous files saved in ${backup_dir}"
