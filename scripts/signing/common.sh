#!/usr/bin/env bash
#
# Shared configuration and helpers for the manual Vault-backed signing stage.
# Sourced by sign-release.sh and package-app-fota.sh. Not meant to be run
# directly.
#
# Run on a node in the secure signing environment, against an already
# authenticated Vault session (see require_vault_session). Override any of the
# path/parameter variables below by exporting them before calling a script; the
# Vault key addresses are hardcoded (DEBUG keys).

# --- Paths -------------------------------------------------------------------

SIGN_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="${APP_DIR:-$(cd "${SIGN_DIR}/../.." && pwd)}"   # this repo (holds signing-out/)

# Signing toolchain. By default these resolve to the vendored copies that
# prepare-environment.sh fetches into scripts/signing/vendor/ - so the secure
# environment needs only this kit plus a Python with the libraries listed in
# vendor/requirements.txt (no NCS west workspace, no network). Override any path
# with the matching env var.
VENDOR_DIR="${VENDOR_DIR:-${SIGN_DIR}/vendor}"

PYTHON="${PYTHON:-/Users/jokv/.defaultpyenv/bin/python3}"
IMGTOOL="${IMGTOOL:-${VENDOR_DIR}/imgtool.py}"          # vendored from sdk-mcuboot
MERGEHEX="${MERGEHEX:-${SIGN_DIR}/mergehex_min.py}"     # bundled in this repo

# NSIB / B0 bootloader helper scripts (vendored from sdk-nrf @ NCS_REVISION).
HASH_PY="${HASH_PY:-${VENDOR_DIR}/bootloader/hash.py}"
VALIDATION_DATA_PY="${VALIDATION_DATA_PY:-${VENDOR_DIR}/bootloader/validation_data.py}"
PROVISION_PY="${PROVISION_PY:-${VENDOR_DIR}/bootloader/provision.py}"
GENERATE_ZIP_PY="${GENERATE_ZIP_PY:-${VENDOR_DIR}/bootloader/generate_zip.py}"

# Outputs and key material.
KEYS_DIR="${KEYS_DIR:-${APP_DIR}/signing-keys}"   # public PEMs fetched from Vault
OUT_DIR="${OUT_DIR:-${APP_DIR}/signing-out}"      # bootloader_only.hex, signed apps, merged images

# Build/sign separation directories:
UNSIGNED_DIR="${UNSIGNED_DIR:-${OUT_DIR}/unsigned}"   # build-unsigned.sh output (CI artifact bundle)
RELEASE_DIR="${RELEASE_DIR:-${OUT_DIR}/release}"      # sign-release.sh output (signed images)
FOTA_DIR="${FOTA_DIR:-${OUT_DIR}/fota}"               # package-app-fota.sh output (dfu_application.zip)
MANIFEST_FILE_NAME="manifest.env"                      # signing parameters captured at build time

# --- Vault key addresses (hardcoded: nRF91 M1 / CELL / REV0 DEBUG keys) -------
#
# Manual signing against an already-authenticated Vault session. The scripts do
# NOT manage VAULT_ADDR / VAULT_TOKEN - they use whatever the current `vault`
# session provides (see require_vault_session). The key addresses are the DEBUG
# keys, hardcoded here:
#
#   pubkeys : vault read  nRF91M1/CELL/REV0/debug/keys/{B0,MCUBOOT}
#   sign    : vault write nRF91M1/CELL/REV0/debug/sign/{B0,MCUBOOT} \
#               input=<b64> prehashed=true hash_algorithm=sha2-256
VAULT_TRANSIT_MOUNT="nRF91M1/CELL/REV0/debug"
# Single B0 / NSIB bootloader signing key (signs MCUboot S0/S1, feeds provisioning).
NSIB_KEY_NAME="B0"
NSIB_KEY_NAMES=("${NSIB_KEY_NAME}")
# MCUboot key (signs the application image).
MCUBOOT_KEY_NAME="MCUBOOT"

# Public PEM paths derived from a Vault key name (fetched fresh from Vault).
nsib_pub_pem()    { echo "${KEYS_DIR}/$1_pub.pem"; }
mcuboot_pub_pem() { echo "${KEYS_DIR}/${MCUBOOT_KEY_NAME}_pub.pem"; }

# --- Output formatting -------------------------------------------------------

_c_red='\033[31m'; _c_grn='\033[32m'; _c_yel='\033[33m'; _c_cya='\033[36m'; _c_rst='\033[0m'
log()  { printf "${_c_cya}[%s]${_c_rst} %s\n" "${SCRIPT_NAME:-signing}" "$*" >&2; }
ok()   { printf "${_c_grn}[%s] %s${_c_rst}\n" "${SCRIPT_NAME:-signing}" "$*" >&2; }
warn() { printf "${_c_yel}[%s] warning:${_c_rst} %s\n" "${SCRIPT_NAME:-signing}" "$*" >&2; }
err()  { printf "${_c_red}[%s] error:${_c_rst} %s\n" "${SCRIPT_NAME:-signing}" "$*" >&2; exit 1; }

# --- Common precondition checks ---------------------------------------------

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || err "required command '$1' not found in PATH. $2"
}

require_file() {
    [ -f "$1" ] || err "${2:-required file} not found: $1"
}

require_python_imgtool() {
    { [ -x "${PYTHON}" ] || command -v "${PYTHON}" >/dev/null 2>&1; } \
        || err "python interpreter not found: ${PYTHON} (set PYTHON=...)"
    require_file "${IMGTOOL}" "imgtool.py"
}

# Confirm we have a usable, authenticated Vault session. We deliberately do NOT
# manage VAULT_ADDR / VAULT_TOKEN here: this stage runs manually on a node in
# the secure signing environment where the operator has already authenticated
# (e.g. `vault login`, token in ~/.vault-token, with VAULT_ADDR pointing at the
# right Vault). We just verify the session works and fail early otherwise.
require_vault_session() {
    require_cmd vault "Install the Vault CLI (or an API-compatible one)."
    require_cmd jq "Install jq."
    vault token lookup >/dev/null 2>&1 || err \
"No authenticated Vault session. Authenticate first, e.g.:
       export VAULT_ADDR=https://vault.example.com
       vault login            # or export VAULT_TOKEN=...
       then re-run this script."
}

# External NSIB signing helper, invoked by sign-release.sh to sign MCUboot S0/S1
# with the Vault B0 key.
VAULT_SIGN_NSIB="${VAULT_SIGN_NSIB:-${SIGN_DIR}/vault-sign-nsib.sh}"
