#!/usr/bin/env bash
#
# prepare-environment.sh - assemble the signing toolchain (run OUTSIDE the
# secure environment, where there is internet access).
#
# Fetches the exact pure-Python helpers the signing stage needs, pinned to the
# build's NCS revision, into scripts/signing/vendor/ :
#   * bootloader helpers  hash.py / validation_data.py / provision.py /
#                         generate_zip.py   from  sdk-nrf @ <NCS_REVISION>
#   * imgtool             imgtool.py + imgtool/ package
#                         from  sdk-mcuboot @ the revision sdk-nrf pins
# (mergehex_min.py is already bundled in this repo.)
#
# Third-party libraries with C extensions (cryptography, intelhex, pyyaml,
# click, cbor2) are NOT vendored - they are not on GitHub and are platform
# specific. The secure environment is expected to provide a Python that already
# has them installed; the exact set is written to vendor/requirements.txt.
#
# Workflow:
#   ./prepare-environment.sh --manifest <bundle>/manifest.env --zip
#   # carry signing-kit.zip into the secure env, unzip, then:
#   ./scripts/signing/sign-release.sh --unsigned-dir <bundle>
#
# Usage:
#   prepare-environment.sh [--ncs-revision REV | --manifest FILE]
#                          [--zip [FILE]] [--vendor-dir DIR]
#
#   --ncs-revision REV   sdk-nrf commit/tag to fetch helpers from.
#   --manifest FILE      read NCS_REVISION from a bundle manifest.env instead.
#   --zip [FILE]         also build a self-contained kit zip
#                        (default: <repo>/signing-kit.zip).
#   --vendor-dir DIR     where to place fetched files (default: ${VENDOR_DIR}).

set -euo pipefail
SCRIPT_NAME="prepare-env"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

# Fallback NCS revision (matches the bundle this kit was first built for). Always
# prefer --manifest / --ncs-revision so the helpers match what you are signing.
DEFAULT_NCS_REVISION="1c36e480279018abc54c42f60df729f9363be95a"

NCS_REVISION=""
MANIFEST=""
MAKE_ZIP=0
ZIP_FILE="${APP_DIR}/signing-kit.zip"

while [ $# -gt 0 ]; do
    case "$1" in
        --ncs-revision) NCS_REVISION="${2:?}"; shift 2 ;;
        --manifest)     MANIFEST="${2:?}"; shift 2 ;;
        --vendor-dir)   VENDOR_DIR="${2:?}"; shift 2 ;;
        --zip)          MAKE_ZIP=1
                        case "${2:-}" in -*|"") ;; *) ZIP_FILE="$2"; shift ;; esac
                        shift ;;
        -h|--help)      sed -n '2,40p' "$0"; exit 0 ;;
        *)              err "unknown argument: $1 (see --help)" ;;
    esac
done

require_cmd curl "Install curl."
require_cmd "${PYTHON}" "set PYTHON=... to a Python 3 with pyyaml available."

# --- GitHub API authentication -----------------------------------------------
# The imgtool fetch walks the GitHub contents API. Unauthenticated that is
# capped at 60 requests/hour per IP (easily hit behind a shared/NAT'd network).
# Authenticating raises it to 5000/hour. Honor GITHUB_TOKEN / GH_TOKEN, else
# fall back to the gh CLI's token if logged in. A token with NO scopes (public
# read only) is enough; create one at https://github.com/settings/tokens .
GITHUB_TOKEN="${GITHUB_TOKEN:-${GH_TOKEN:-}}"
if [ -z "${GITHUB_TOKEN}" ] && command -v gh >/dev/null 2>&1; then
    GITHUB_TOKEN="$(gh auth token 2>/dev/null || true)"
fi
export GITHUB_TOKEN
if [ -n "${GITHUB_TOKEN}" ]; then
    log "Using authenticated GitHub API requests (5000/hr limit)"
else
    warn "no GITHUB_TOKEN/GH_TOKEN and no gh login - using unauthenticated GitHub API (60/hr).
       If you hit 'rate limit exceeded', set one:
       export GITHUB_TOKEN=<a token from https://github.com/settings/tokens>
       (no scopes needed), or run 'gh auth login', then re-run this script."
fi

# --- Resolve the NCS revision ------------------------------------------------

if [ -n "${MANIFEST}" ]; then
    require_file "${MANIFEST}" "manifest.env"
    # shellcheck disable=SC1090
    . "${MANIFEST}"
    NCS_REVISION="${NCS_REVISION:?manifest.env has no NCS_REVISION}"
elif [ -z "${NCS_REVISION}" ]; then
    NCS_REVISION="${DEFAULT_NCS_REVISION}"
    warn "no --ncs-revision/--manifest given; using built-in default ${NCS_REVISION}"
fi
log "Target sdk-nrf revision: ${NCS_REVISION}"

NRF_RAW="https://raw.githubusercontent.com/nrfconnect/sdk-nrf/${NCS_REVISION}"

# --- 1. Bootloader helper scripts (sdk-nrf) ----------------------------------

BOOT_DIR="${VENDOR_DIR}/bootloader"
mkdir -p "${BOOT_DIR}"
log "Fetching bootloader helpers from sdk-nrf"
for s in hash.py validation_data.py provision.py generate_zip.py; do
    curl -fsSL "${NRF_RAW}/scripts/bootloader/${s}" -o "${BOOT_DIR}/${s}" \
        || err "failed to fetch scripts/bootloader/${s} from sdk-nrf @ ${NCS_REVISION}"
    [ -s "${BOOT_DIR}/${s}" ] || err "fetched empty file: ${s}"
    log "  + bootloader/${s}"
done

# --- 2. Resolve the mcuboot revision sdk-nrf pins ----------------------------

log "Resolving mcuboot revision from sdk-nrf west.yml"
WEST_TMP="$(mktemp)"; trap 'rm -f "${WEST_TMP}"' EXIT
curl -fsSL "${NRF_RAW}/west.yml" -o "${WEST_TMP}" \
    || err "failed to fetch west.yml from sdk-nrf @ ${NCS_REVISION}"
MCUBOOT_INFO="$("${PYTHON}" - "${WEST_TMP}" <<'PY'
import sys, yaml
m = yaml.safe_load(open(sys.argv[1]))["manifest"]
remotes = {r["name"]: r["url-base"].rstrip("/") for r in m.get("remotes", [])}
default_remote = m.get("defaults", {}).get("remote")
proj = next((p for p in m["projects"] if p.get("name") == "mcuboot"), None)
if proj is None:
    sys.exit("mcuboot project not found in west.yml")
remote = proj.get("remote", default_remote)
repo = proj.get("repo-path", proj["name"])
owner = remotes[remote].rsplit("/", 1)[-1]   # https://github.com/nrfconnect -> nrfconnect
print(owner, repo, proj["revision"])
PY
)" || err "failed to parse mcuboot revision from west.yml"
read -r MCUBOOT_OWNER MCUBOOT_REPO MCUBOOT_REV <<< "${MCUBOOT_INFO}"
[ -n "${MCUBOOT_REV}" ] || err "could not resolve mcuboot revision from west.yml"
log "  mcuboot: ${MCUBOOT_OWNER}/${MCUBOOT_REPO} @ ${MCUBOOT_REV}"

# --- 3. imgtool (sdk-mcuboot): wrapper + package ------------------------------

MCUBOOT_RAW="https://raw.githubusercontent.com/${MCUBOOT_OWNER}/${MCUBOOT_REPO}/${MCUBOOT_REV}"
log "Fetching imgtool from sdk-mcuboot"
curl -fsSL "${MCUBOOT_RAW}/scripts/imgtool.py" -o "${VENDOR_DIR}/imgtool.py" \
    || err "failed to fetch scripts/imgtool.py"
grep -q "from imgtool import main" "${VENDOR_DIR}/imgtool.py" \
    || err "fetched imgtool.py does not look like the expected wrapper"

# The imgtool package is a directory tree (incl. keys/); walk it via the GitHub
# contents API so we pick up every module regardless of mcuboot version.
"${PYTHON}" - "${MCUBOOT_OWNER}" "${MCUBOOT_REPO}" "${MCUBOOT_REV}" \
              "scripts/imgtool" "${VENDOR_DIR}/imgtool" <<'PY'
import sys, os, json, urllib.request
owner, repo, ref, src, dest = sys.argv[1:6]
api = f"https://api.github.com/repos/{owner}/{repo}/contents"
token = os.environ.get("GITHUB_TOKEN") or ""

def get(url):
    headers = {
        "User-Agent": "prepare-environment",
        "Accept": "application/vnd.github+json",
    }
    # Authenticate API calls (api.github.com) to lift the 60/hr anon limit.
    # download_url points at raw.githubusercontent.com - no token needed there.
    if token and url.startswith("https://api.github.com/"):
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req) as f:
        return f.read()

def walk(path, dst):
    items = json.loads(get(f"{api}/{path}?ref={ref}"))
    os.makedirs(dst, exist_ok=True)
    count = 0
    for it in items:
        if it["type"] == "dir":
            count += walk(it["path"], os.path.join(dst, it["name"]))
        elif it["type"] == "file":
            with open(os.path.join(dst, it["name"]), "wb") as o:
                o.write(get(it["download_url"]))
            print(f"  + imgtool/{os.path.relpath(os.path.join(dst, it['name']), dest)}", file=sys.stderr)
            count += 1
    return count

n = walk(src, dest)
print(f"fetched {n} imgtool files", file=sys.stderr)
PY

# --- 4. requirements + provenance --------------------------------------------

cat > "${VENDOR_DIR}/requirements.txt" <<'REQ'
# Python libraries the vendored signing scripts import. They are NOT bundled in
# the kit (C extensions, platform specific). The secure environment's Python
# must provide them. Pin exact versions to your validated toolchain.
cryptography
intelhex
pyyaml
click
cbor2
REQ

cat > "${VENDOR_DIR}/VENDOR_MANIFEST" <<EOF
# Provenance of the vendored signing toolchain (prepare-environment.sh).
PREPARED_ON="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
NCS_REVISION="${NCS_REVISION}"
NCS_SOURCE="https://github.com/nrfconnect/sdk-nrf @ ${NCS_REVISION}"
MCUBOOT_SOURCE="https://github.com/${MCUBOOT_OWNER}/${MCUBOOT_REPO} @ ${MCUBOOT_REV}"
EOF

ok "Toolchain vendored into ${VENDOR_DIR}"

# --- 5. Optional: build the self-contained kit zip ---------------------------

if [ "${MAKE_ZIP}" = "1" ]; then
    require_cmd zip "Install zip, or omit --zip and copy scripts/signing/ manually."
    rm -f "${ZIP_FILE}"
    # Kit = the signing scripts + vendored toolchain + top-level README. The
    # unsigned bundle is carried separately (it is the thing being signed).
    ( cd "${APP_DIR}" && zip -rq "${ZIP_FILE}" \
        scripts/signing README.md \
        -x '*/__pycache__/*' '*.pyc' )
    ok "Signing kit: ${ZIP_FILE}"
    log "Carry it into the secure env, unzip, then run scripts/signing/sign-release.sh"
fi
