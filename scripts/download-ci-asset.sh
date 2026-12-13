#!/bin/bash
# Download to a temporary file. Callers must verify its pinned digest before use.
set -euo pipefail
url=$1
output=$2
timeout=$3

for attempt in 1 2 3; do
  if http=$(curl --disable --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
    --connect-timeout 15 --max-time "$timeout" --write-out '%{http_code}' --output "$output" "$url"); then
    exit 0
  else
    status=$?
  fi
  # curl's default --retry omits TLS handshake failures and truncated transfers.
  # Do not retry permanent HTTP failures, certificate errors or invalid digests.
  case "$status:$http" in
    5:*|6:*|7:*|18:*|28:*|35:*|52:*|55:*|56:*|92:*|22:408|22:429|22:500|22:502|22:503|22:504) ;;
    *) exit "$status" ;;
  esac
  if [[ $attempt == 3 ]]; then exit "$status"; fi
  echo "Transient download failure (curl $status, HTTP $http), retry $attempt/2" >&2
  sleep "$attempt"
done
