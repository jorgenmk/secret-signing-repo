#!/usr/bin/env bash
#
# sign-release.sh - secure signing environment, "sign all"
#
# Run manually on a node in the secure signing environment, against an already
# authenticated Vault session. Consumes an unsigned artifact bundle and signs
# every layer with the DEBUG keys held in Vault (private keys never on disk):
#   * B0 provisioning  : provision.py with the B0 PUBLIC key
#   * MCUboot S0/S1     : hash -> Vault(B0) -> validation_data  (B0 signs MCUboot)
#   * Application       : imgtool digest -> Vault(MCUBOOT) -> fix-sig
#
# Two modes:
#   full (default)        Sign everything and emit a REUSABLE bootloader.
#   --use-bootloader HEX  Re-sign only the application and merge it onto an
#                         already-signed bootloader_signed.hex from a previous
#                         run. Skips B0 provisioning + MCUboot S0/S1 signing, so
#                         it needs only the MCUBOOT key (not B0) and only the
#                         unsigned app. The bootloader must have been signed with
#                         the SAME MCUBOOT key, or the app will not verify.
#
# Emits (under signing-out/release/):
#   bootloader_signed.hex   b0 + provisioning + B0-signed MCUboot S0/S1   <-- REUSABLE
#                           (full mode only; merge a freshly signed app onto this
#                            later with --use-bootloader, no rebuild)
#   app_signed.hex / .bin   Vault-signed application image
#   full.hex                bootloader + app_signed.hex (flashable)
#   manifest.env            copied through for package-app-fota.sh
#
# Required:
#   * an authenticated Vault session reaching the DEBUG keys (see common.sh)
#   * unsigned bundle + manifest.env in ${UNSIGNED_DIR}
#
# Options:
#   --unsigned-dir DIR    Input bundle dir. Default: ${UNSIGNED_DIR}
#   --use-bootloader HEX  Reuse an exported signed bootloader (see above).

set -euo pipefail
SCRIPT_NAME="sign-release"
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"

USE_BOOTLOADER=""
while [ $# -gt 0 ]; do
    case "$1" in
        --unsigned-dir)    UNSIGNED_DIR="${2:?}"; shift 2 ;;
        --use-bootloader)  USE_BOOTLOADER="${2:?}"; shift 2 ;;
        -h|--help)         sed -n '2,35p' "$0"; exit 0 ;;
        *)                 err "unknown argument: $1 (see --help)" ;;
    esac
done

# --- Preconditions -----------------------------------------------------------

require_python_imgtool
require_file "${MERGEHEX}" "mergehex.py"
if [ -n "${USE_BOOTLOADER}" ]; then
    require_file "${USE_BOOTLOADER}" "reusable signed bootloader (--use-bootloader)"
else
    # Bootloader signing helpers - only needed when (re)building the bootloader.
    require_file "${VALIDATION_DATA_PY}" "validation_data.py"
    require_file "${HASH_PY}" "hash.py"
    require_file "${PROVISION_PY}" "provision.py"
fi
require_vault_session

# Fetch the PUBLIC verification keys straight from Vault (public material - no
# separate provisioning/export step needed): the MCUboot pubkey feeds the app
# fix-sig/verify; the B0 pubkey (full mode only) feeds provisioning and
# validation_data.
mkdir -p "${KEYS_DIR}"
fetch_pubkey() {  # fetch_pubkey <key-name>  ->  KEYS_DIR/<name>_pub.pem
    local name="$1" out="${KEYS_DIR}/$1_pub.pem"
    vault read -format=json "${VAULT_TRANSIT_MOUNT}/keys/${name}" \
        | jq -r '.data.keys | to_entries | max_by(.key|tonumber) | .value.public_key' > "${out}"
    grep -q "BEGIN PUBLIC KEY" "${out}" \
        || err "could not fetch public key '${name}' from Vault (${VAULT_TRANSIT_MOUNT})"
}
log "Fetching public verification keys from Vault (${VAULT_TRANSIT_MOUNT})"
fetch_pubkey "${MCUBOOT_KEY_NAME}"
[ -z "${USE_BOOTLOADER}" ] && fetch_pubkey "${NSIB_KEY_NAME}"

MANIFEST="${UNSIGNED_DIR}/${MANIFEST_FILE_NAME}"
[ -f "${MANIFEST}" ] || err \
"unsigned bundle not found: ${MANIFEST}
       Run build-unsigned.sh first, or pass --unsigned-dir <dir>."
# shellcheck disable=SC1090
. "${MANIFEST}"

U_APP="${UNSIGNED_DIR}/app_unsigned.hex"
require_file "${U_APP}" "unsigned artifact"

mkdir -p "${RELEASE_DIR}"
WORK="$(mktemp -d)"; trap 'rm -rf "${WORK}"' EXIT

if [ -n "${USE_BOOTLOADER}" ]; then
    log "Re-signing app only (MCUboot key=${MCUBOOT_KEY_NAME}); reusing bootloader ${USE_BOOTLOADER}"
else
    log "Signing release: NSIB=${NSIB_KEY_NAME}, MCUboot app key=${MCUBOOT_KEY_NAME}"

    U_B0="${UNSIGNED_DIR}/b0.hex"
    U_S0="${UNSIGNED_DIR}/mcuboot_s0.hex"
    U_S1="${UNSIGNED_DIR}/mcuboot_s1.hex"
    for f in "${U_B0}" "${U_S0}" "${U_S1}"; do require_file "$f" "unsigned artifact"; done

    NSIB_NAME="${NSIB_KEY_NAME}"
    NSIB_PUB="$(nsib_pub_pem "${NSIB_NAME}")"

    # --- 1. B0 provisioning data (B0 public key) -----------------------------

    # provision.py splits --public-key-files on commas (despite the help text).
    PROV_PUBS=""
    for k in "${NSIB_KEY_NAMES[@]}"; do
        PROV_PUBS="${PROV_PUBS:+${PROV_PUBS},}$(nsib_pub_pem "$k")"
    done
    PROVISION_HEX="${RELEASE_DIR}/provision.hex"
    log "Generating B0 provisioning (provision.py) with ${#NSIB_KEY_NAMES[@]} public keys"
    "${PYTHON}" "${PROVISION_PY}" \
        --s0-addr "${PROV_S0_ADDR}" --s1-addr "${PROV_S1_ADDR}" \
        --provision-addr "${PROV_ADDR}" \
        --public-key-files "${PROV_PUBS}" \
        --output "${PROVISION_HEX}" \
        --max-size "${PROV_MAX_SIZE}" \
        --num-counter-slots-version "${PROV_COUNTER_SLOTS}" \
        --otp-write-width "${PROV_OTP_WIDTH}"

    # --- 2. B0 signs MCUboot (S0 + S1) via Vault -----------------------------

    sign_mcuboot_slot() {  # <unsigned-hex> <out-name>
        local in_hex="$1" out_name="$2"
        local sha="${WORK}/${out_name}.sha256" sig="${WORK}/${out_name}.signature"
        local out_hex="${RELEASE_DIR}/${out_name}.hex" out_bin="${RELEASE_DIR}/${out_name}.bin"

        log "  ${out_name}: hash -> Vault(${NSIB_NAME}) -> validation_data"
        "${PYTHON}" "${HASH_PY}" --in "${in_hex}" --skip "${VAL_SKIP}" > "${sha}"
        NSIB_SIG_FORMAT=raw PYTHON="${PYTHON}" "${VAULT_SIGN_NSIB}" "${NSIB_NAME}" "${sha}" > "${sig}"
        [ "$(wc -c < "${sig}" | tr -d ' ')" = "64" ] || err "expected 64-byte raw NSIB signature for ${out_name}"
        "${PYTHON}" "${VALIDATION_DATA_PY}" \
            --input "${in_hex}" --skip "${VAL_SKIP}" --offset "${VAL_OFFSET}" \
            --signature "${sig}" --public-key "${NSIB_PUB}" \
            --magic-value "${MAGIC_VALUE}" \
            --output-hex "${out_hex}" --output-bin "${out_bin}"
    }
    sign_mcuboot_slot "${U_S0}" "signed_by_b0_mcuboot"
    sign_mcuboot_slot "${U_S1}" "signed_by_b0_mcuboot_s1_variant"
fi

# --- 3. MCUboot signs the application via Vault ------------------------------

APP_PUB="$(mcuboot_pub_pem)"   # fetched from Vault above

APP_ARGS=( sign --version "${APP_VERSION}" --slot-size "${APP_SLOT_SIZE}"
           --header-size "${APP_HEADER_SIZE}" --pad-header --align "${APP_ALIGN}" )
APP_DIGEST="${WORK}/app.digest"; APP_SIG="${WORK}/app.sig.b64"
APP_HEX="${RELEASE_DIR}/app_signed.hex"; APP_BIN="${RELEASE_DIR}/app_signed.bin"

log "  app: imgtool digest -> Vault(${MCUBOOT_KEY_NAME}) -> fix-sig"
"${PYTHON}" "${IMGTOOL}" "${APP_ARGS[@]}" -k "${APP_PUB}" --vector-to-sign digest "${U_APP}" "${APP_DIGEST}"
APP_DIGEST_B64="$(base64 < "${APP_DIGEST}" | tr -d '\n')"
APP_VAULT_SIG="$(vault write -format=json "${VAULT_TRANSIT_MOUNT}/sign/${MCUBOOT_KEY_NAME}" \
        input="${APP_DIGEST_B64}" prehashed=true hash_algorithm=sha2-256 \
        marshaling_algorithm=asn1 | jq -r '.data.signature')"
[ -n "${APP_VAULT_SIG}" ] && [ "${APP_VAULT_SIG}" != "null" ] || err "Vault returned no app signature"
printf '%s' "${APP_VAULT_SIG#vault:v*:}" > "${APP_SIG}"
"${PYTHON}" "${IMGTOOL}" "${APP_ARGS[@]}" --fix-sig "${APP_SIG}" --fix-sig-pubkey "${APP_PUB}" "${U_APP}" "${APP_HEX}"
"${PYTHON}" "${IMGTOOL}" "${APP_ARGS[@]}" --fix-sig "${APP_SIG}" --fix-sig-pubkey "${APP_PUB}" "${U_APP}" "${APP_BIN}"
"${PYTHON}" "${IMGTOOL}" verify -k "${APP_PUB}" "${APP_HEX}" >/dev/null || err "app signature verification FAILED"

# --- 4. Merge: reusable bootloader, then full image --------------------------

FULL_HEX="${RELEASE_DIR}/full.hex"
if [ -n "${USE_BOOTLOADER}" ]; then
    BOOTLOADER_HEX="${USE_BOOTLOADER}"
    log "Reusing exported bootloader: ${BOOTLOADER_HEX}"
else
    BOOTLOADER_HEX="${RELEASE_DIR}/bootloader_signed.hex"
    log "Merging reusable bootloader image -> ${BOOTLOADER_HEX}"
    "${PYTHON}" "${MERGEHEX}" -o "${BOOTLOADER_HEX}" \
        "${U_B0}" "${PROVISION_HEX}" \
        "${RELEASE_DIR}/signed_by_b0_mcuboot.hex" \
        "${RELEASE_DIR}/signed_by_b0_mcuboot_s1_variant.hex"
fi
log "Merging full flashable image -> ${FULL_HEX}"
"${PYTHON}" "${MERGEHEX}" -o "${FULL_HEX}" "${BOOTLOADER_HEX}" "${APP_HEX}"

cp "${MANIFEST}" "${RELEASE_DIR}/${MANIFEST_FILE_NAME}"

ok "Release signed."
log "Bootloader          : ${BOOTLOADER_HEX}$([ -n "${USE_BOOTLOADER}" ] && echo ' (reused)')"
log "Signed app          : ${APP_HEX} / ${APP_BIN}"
log "Full flashable image: ${FULL_HEX}"
log "Next app FOTA package: ./package-app-fota.sh"
