
#!/usr/bin/env bash

set +x
set -Eeuo pipefail
umask 077

cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

die() {
  printf 'Any-Sync initialization: %s\n' "$*" >&2
  exit 1
}

for key in EXTERNAL_LISTEN_HOSTS S3_ENDPOINT S3_BUCKET S3_REGION AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY; do
  [[ -n "${!key:-}" ]] || die "Required runtime variable $key is missing."
done

[[ "$EXTERNAL_LISTEN_HOSTS" == 10.77.0.3 ]] || die 'Unexpected external network address.'

S3_ENDPOINT=${S3_ENDPOINT%/}
export S3_ENDPOINT

[[ "$S3_ENDPOINT" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die 'Use an HTTPS S3 endpoint without a bucket path.'
[[ "$S3_BUCKET" =~ ^[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]$ ]] || die 'Invalid S3 bucket name.'
[[ "$S3_REGION" =~ ^[A-Za-z0-9-]+$ ]] || die 'Invalid S3 region.'
[[ "$AWS_ACCESS_KEY_ID" =~ ^[A-Za-z0-9_+=./-]+$ ]] || die 'Unsupported S3 access key characters.'
[[ "$AWS_SECRET_ACCESS_KEY" =~ ^[A-Za-z0-9_+=./-]+$ ]] || die 'Unsupported S3 secret key characters.'

mkdir -p etc storage
chmod 700 etc storage

exec 9>storage/.coolify-init.lock
flock -n 9 || die 'Another initializer holds the persistent storage lock.'

marker=etc/.coolify-init.sha256

fingerprint=$(python3 - <<'PY'
import os, json, hashlib

names = (
    "EXTERNAL_LISTEN_HOSTS",
    "S3_ENDPOINT",
    "S3_BUCKET",
    "S3_REGION",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
)

encoded = json.dumps(
    {key: os.environ[key] for key in names},
    sort_keys=True,
    separators=(",", ":")
).encode()

print(hashlib.sha256(encoded).hexdigest())
PY
)

verify_config() {
  [[ -s etc/client.yml ]] || die 'Client configuration missing.'

  [[ -s etc/any-sync-coordinator/config.yml && -s etc/any-sync-coordinator/network.yml ]] || die 'Coordinator configuration missing.'

  for node in any-sync-filenode any-sync-node-1 any-sync-node-2 any-sync-node-3 any-sync-consensusnode; do
    [[ -s "etc/$node/config.yml" ]] || die "$node configuration missing."
  done

  [[ -d etc/.aws && -n "$(find etc/.aws -maxdepth 1 -type f -print -quit)" ]] || die 'S3 credential files missing.'

  grep -Fq -- "$S3_ENDPOINT" etc/any-sync-filenode/config.yml || die 'Configured S3 endpoint did not match.'
  grep -Fq -- "$S3_BUCKET" etc/any-sync-filenode/config.yml || die 'Configured S3 bucket did not match.'
  grep -Fq -- "$EXTERNAL_LISTEN_HOSTS" etc/client.yml || die 'Private client address did not match.'
}

if [[ -f "$marker" ]]; then
  [[ "$(<"$marker")" == "$fingerprint" ]] || die 'S3 settings or client address changed. Preserve the existing identities and update the generated configuration deliberately; refusing to reinitialize.'

  verify_config

  printf 'Existing network configuration verified; initialization already completed.\n'
  exit 0
fi

if [[ -n "$(find etc -mindepth 1 -type f -print -quit)" ]] ||
   [[ -n "$(find storage -mindepth 1 -type f ! -name '.coolify-init.lock' -print -quit)" ]]; then
  die 'Persistent files exist without a completed initialization marker. Inspect the existing configuration and data before proceeding.'
fi

[[ -f .env.example && -f docker-generateconfig/init.sh ]] || die 'The official initialization files are missing.'

python3 - <<'PY'
from pathlib import Path
import os, re

keys = (
    "EXTERNAL_LISTEN_HOSTS",
    "S3_ENDPOINT",
    "S3_BUCKET",
    "S3_REGION",
    "AWS_ACCESS_KEY_ID",
    "AWS_SECRET_ACCESS_KEY",
    "ANY_SYNC_NODE_VERSION",
    "ANY_SYNC_COORDINATOR_VERSION",
    "ANY_SYNC_FILENODE_VERSION",
    "ANY_SYNC_CONSENSUSNODE_VERSION",
    "MONGO_VERSION",
    "REDIS_VERSION",
)

values = {}

for key in keys:
    value = os.environ.get(key)

    if not value:
        raise SystemExit(f"Required runtime environment variable {key} missing")

    if not re.fullmatch(r"[A-Za-z0-9_+=./:-]+", value):
        raise SystemExit(f"Unsupported characters in {key}")

    values[key] = value

values.update(
    STORAGE_DIR="./storage",
    ANY_SYNC_DAEMONS_MEMORY_LIMIT="500M"
)

data = Path(".env.example").read_text()

for key, value in values.items():
    data, count = re.subn(
        rf"^{re.escape(key)}=.*$",
        lambda _: f"{key}={value}",
        data,
        flags=re.MULTILINE
    )

    if count != 1:
        raise SystemExit(
            f"Upstream .env.example changed: expected one assignment for {key}"
        )

with Path(".env").open("w") as f:
    f.write(data)

Path(".env").chmod(0o600)
PY

printf 'Generating the official network configuration.\n'

if ! bash docker-generateconfig/init.sh >storage/.coolify-init.log 2>&1; then
  die 'Official initializer failed. Inspect the protected log on the server; do not share secrets or retry by deleting data.'
fi

verify_config

printf '%s\n' "$fingerprint" >"${marker}.tmp"
chmod 600 "${marker}.tmp"
mv -- "${marker}.tmp" "$marker"

printf 'Official Any-Sync configuration created and verified.\n'
