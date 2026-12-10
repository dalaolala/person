#!/usr/bin/env bash
set -Eeuo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"
trap 'echo "Installation failed. Check the error above; existing data volumes are preserved." >&2' ERR

if ! command -v docker >/dev/null 2>&1; then
  echo 'Docker is required. Install Docker Engine and the Compose plugin, then run this script again.' >&2
  exit 1
fi
if ! docker info >/dev/null 2>&1; then
  echo 'Cannot connect to Docker. Start Docker and ensure your user has access (or run sudo bash install.sh).' >&2
  exit 1
fi
if ! docker compose version >/dev/null 2>&1; then
  echo 'Docker Compose v2 is required. Install the Docker Compose plugin.' >&2
  exit 1
fi

echo 'Building and starting campus...'
docker compose up -d --build --wait --wait-timeout 120
echo 'Ready. Published address:'
docker compose port campus 3000
echo 'Open that port on localhost or your server IP in a browser.'
echo 'First installation: save the initial admin credentials shown below.'
docker compose logs --no-color --tail=20 campus
echo 'Logs: docker compose logs -f campus'
echo 'Stop: docker compose down'
echo 'Update: update the source, then run bash install.sh again.'
