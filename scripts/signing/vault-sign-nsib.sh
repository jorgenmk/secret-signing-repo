#!/usr/bin/env bash
#
# NSIB external signing helper - signs a firmware hash with a Vault key.
#
# Called by sign-release.sh as:
#     vault-sign-nsib.sh <key-name> <hash_file> [> <signature_file>]
# It hands us the firmware hash and expects an ECDSA signature on stdout. We sign
# with the named Vault key (the B0 debug key) - the private key never leaves
# Vault. This corresponds to:
#     vault write nRF91M1/CELL/REV0/debug/sign/B0 input=<b64> hash_algorithm=sha2-256
#
# do_sign.py (the built-in signer this replaces) computes
#   ECDSA_P256( SHA256( <hash_file contents> ) )
# so we sign the hash-file contents with Vault doing the SHA256.
#
# This emits raw 64-byte r||s (matching do_sign.py / the NSIB validation-data
# path); set NSIB_SIG_FORMAT=der to emit DER instead.
#
# Assumes an already-authenticated Vault session (VAULT_ADDR set, vault login
# done). It does not manage VAULT_ADDR / VAULT_TOKEN itself.

set -euo pipefail

KEY_NAME="${1:?vault-sign-nsib: key name required as first arg}"
HASH_FILE="${2:?vault-sign-nsib: hash file required as second arg}"

# Allow "> <file>" to be passed as literal trailing args.
OUT_FILE=""
[ "${3:-}" = ">" ] && OUT_FILE="${4:-}"

# Vault signs as DER (asn1). For the NSIB validation-data path we then convert
# DER -> raw 64-byte r||s, matching do_sign.py (the built-in signer).
SIG_FORMAT="${NSIB_SIG_FORMAT:-raw}"

B64_IN="$(base64 < "${HASH_FILE}" | tr -d '\n')"
SIG="$(vault write -field=signature \
        "${VAULT_TRANSIT_MOUNT:-nRF91M1/CELL/REV0/debug}/sign/${KEY_NAME}" \
        input="${B64_IN}" \
        hash_algorithm=sha2-256 \
        marshaling_algorithm=asn1)"

PY="${PYTHON:-python3}"
emit() {
    local der_b64="${SIG#vault:v*:}"
    if [ "${SIG_FORMAT}" = "der" ]; then
        printf '%s' "${der_b64}" | base64 -d
    else
        # DER -> raw r||s (two 32-byte big-endian integers), as do_sign.py does.
        printf '%s' "${der_b64}" | base64 -d | "${PY}" -c '
import sys
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
r, s = decode_dss_signature(sys.stdin.buffer.read())
sys.stdout.buffer.write(r.to_bytes(32, "big") + s.to_bytes(32, "big"))'
    fi
}
if [ -n "${OUT_FILE}" ]; then emit > "${OUT_FILE}"; else emit; fi
