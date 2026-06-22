# secret-signing-repo

Private signing stage for the `ncs-serial-modem` secure-boot pipeline. It takes
the **unsigned** artifact bundle built by the public repo, signs every layer with
keys held in **HashiCorp Vault** (private keys never leave Vault), and produces
the signed images.

```
[ public: ncs-serial-modem ]            [ private: secret-signing-repo ]
  build (no keys) ──► unsigned-bundle ──►  sign with Vault ──► signed-release
                       (artifact)           (this repo, secure node)
```

This stage is run **manually on a node inside the secure signing environment**,
against an **already-authenticated Vault session**. The scripts do not manage
Vault credentials themselves — you log in to Vault first, then run the script.

It works in two phases, so the secure env stays minimal and offline:

1. **Prepare (outside the secure env, has internet).** `prepare-environment.sh`
   fetches the exact signing helpers — pinned to the build's NCS revision — and
   packs a small self-contained kit zip.
2. **Sign (inside the secure env, no internet).** Carry the kit in, unzip,
   authenticate to Vault, run `sign-release.sh`.

## Phase 1 — prepare the signing kit (outside the secure env)

```sh
./scripts/signing/prepare-environment.sh --manifest <bundle>/manifest.env --zip
# -> signing-kit.zip
```

This fetches into `scripts/signing/vendor/` (then zips the whole signing kit):
- `hash.py` / `validation_data.py` / `provision.py` / `generate_zip.py` from
  **sdk-nrf** at the `NCS_REVISION` recorded in the bundle's `manifest.env`;
- `imgtool` (wrapper + package) from **sdk-mcuboot** at the revision sdk-nrf
  pins for that NCS revision.

`mergehex_min.py` is already bundled in the repo. Everything fetched is pure
Python; provenance is recorded in `vendor/VENDOR_MANIFEST`.

Pass `--ncs-revision <rev>` instead of `--manifest` to pin explicitly. The
vendored files are byte-identical to a matching local NCS west workspace, so the
signed output matches what the build produced.

## Phase 2 — prerequisites in the secure env

- Vault CLI and `jq` installed.
- A `vault` session authenticated to the Vault that holds the keys:
  ```sh
  export VAULT_ADDR=https://vault.example.com
  vault login          # or export VAULT_TOKEN=...
  ```
  The script reuses this session; it never sets or requires `VAULT_ADDR` /
  `VAULT_TOKEN` itself, and fails early with a clear message if you are not
  logged in.
- A Python 3 with the libraries in `scripts/signing/vendor/requirements.txt`
  (`cryptography`, `intelhex`, `pyyaml`, `click`, `cbor2`) installed. Point
  `PYTHON=...` at it if it is not the default in `common.sh`. These C-extension
  libs are intentionally **not** in the kit — provide them on the node.
- The signing kit (`signing-kit.zip` from phase 1), unzipped. Override any tool
  path with `IMGTOOL` / `MERGEHEX` / `HASH_PY` / … if needed.
- The unsigned bundle (`b0.hex`, `mcuboot_s0.hex`, `mcuboot_s1.hex`,
  `app_unsigned.hex`, `manifest.env`) from the public-repo build, placed in
  `signing-out/unsigned/` (or pass `--unsigned-dir <dir>`).

## Keys (hardcoded — DEBUG)

The key addresses are hardcoded in `scripts/signing/common.sh` to the **nRF91 M1
/ CELL / REV0 debug** keys:

| Purpose | Vault key | Read pubkey | Create signature |
|---|---|---|---|
| B0 / NSIB bootloader | `B0` | `vault read nRF91M1/CELL/REV0/debug/keys/B0` | `vault write nRF91M1/CELL/REV0/debug/sign/B0 …` |
| MCUboot application | `MCUBOOT` | `vault read nRF91M1/CELL/REV0/debug/keys/MCUBOOT` | `vault write nRF91M1/CELL/REV0/debug/sign/MCUBOOT …` |

Signatures are created with `input=<base64> prehashed=true hash_algorithm=sha2-256`
(Vault returns ASN.1/DER, which the scripts convert as each layer needs).

To point at different keys (e.g. production), edit the `VAULT_TRANSIT_MOUNT`,
`NSIB_KEY_NAME` and `MCUBOOT_KEY_NAME` values in `common.sh`.

## Phase 2 — sign

```sh
# In the secure env, after unzipping the kit and authenticating to Vault:
./scripts/signing/sign-release.sh                 # signs the bundle in signing-out/unsigned/
./scripts/signing/package-app-fota.sh             # builds dfu_application.zip from the signed app
```

`sign-release.sh` does:
1. **B0 provisioning** — `provision.py` with the `B0` public key.
2. **MCUboot S0/S1** — hash → Vault (`B0`) → `validation_data` (B0 signs MCUboot).
3. **Application** — `imgtool` digest → Vault (`MCUBOOT`) → `--fix-sig`.
4. Merges a reusable `bootloader_signed.hex` and a flashable `full.hex`.

Outputs land in `signing-out/release/` (and `signing-out/fota/` for the FOTA zip).

### Re-signing a new app onto an existing bootloader

The bootloader (steps 1–2) changes rarely. To cut a new application release
against an already-signed bootloader, pass `--use-bootloader` with the
`bootloader_signed.hex` saved from a previous full run:

```sh
./scripts/signing/sign-release.sh \
    --unsigned-dir <new-app-bundle> \
    --use-bootloader path/to/bootloader_signed.hex
./scripts/signing/package-app-fota.sh
```

This skips B0 provisioning and the MCUboot S0/S1 signing — it only signs the new
app (step 3) and merges it onto the supplied bootloader. So it needs only the
**`MCUBOOT`** key (not `B0`) and only `app_unsigned.hex` + `manifest.env` in the
bundle. The bootloader must have been signed with the **same `MCUBOOT` key**, or
the app will fail to verify against the baked-in public key.

## Security notes

- **Keys never leave Vault.** Vault signs; only *public* keys are ever written
  to disk (fetched fresh from Vault at sign time). A compromised signing node
  cannot exfiltrate a private key.
- **Build/sign separation.** The public build has no keys and cannot sign. Signing
  happens only here, on a node in the secure environment, by an authenticated
  operator.
- **You sign whatever the bundle contains.** This protects the *key*, not *build
  integrity*: verify the provenance of the unsigned bundle (source commit, the
  `sdk-nrf` revision recorded in `manifest.env`) before signing — a poisoned
  build would otherwise be faithfully signed.
- **Minimal, reproducible toolchain in the secure env.** The kit carries only
  pure-Python helpers pinned to the build's NCS / mcuboot revisions
  (`vendor/VENDOR_MANIFEST`); nothing is fetched from the network at sign time.
  The third-party C-extension libs are provided by the node's Python, not the
  kit. Re-running `prepare-environment.sh` reproduces the kit from upstream.
- **These are DEBUG keys.** For production, repoint the key addresses in
  `common.sh` and run on the appropriately-restricted node / Vault session.
