# secret-signing-repo

Private signing stage for the `ncs-serial-modem` secure-boot pipeline. It pulls
the **unsigned** artifact bundle built by the public repo, signs every layer with
keys held in **HashiCorp Vault** (private keys never leave Vault), and publishes
the signed images.

```
[ public: ncs-serial-modem ]            [ private: secret-signing-repo ]
  build (no keys) ──► unsigned-bundle ──►  sign with Vault ──► signed-release
                       (artifact)           (this repo, secret env)
```

## Usage

Run **Actions ▸ Sign release ▸ Run workflow** with:
- `build_run_id` — the run ID of the public-repo build that produced `unsigned-bundle`
- `upstream_repo` — `owner/ncs-serial-modem`

### Required secrets
| Secret | What |
|---|---|
| `VAULT_ADDR` | Vault endpoint (e.g. `https://vault.example.com`) |
| `VAULT_TOKEN` | **least-privilege** Vault token: `transit/sign/*` + key read only — *never* root |
| `UPSTREAM_TOKEN` | PAT with **Actions: Read** on the public repo (this repo's `GITHUB_TOKEN` cannot read another repo's artifacts) |

The signing scripts are copied from `ncs-serial-modem` (`scripts/signing/`); the
NCS bootloader helpers are fetched at the exact `sdk-nrf` revision recorded in
the bundle's `manifest.env`.

## Demo vs production
- **Demo:** GitHub-hosted runner (`runs-on: ubuntu-24.04`). The Vault token and
  signing therefore run on shared GitHub infrastructure.
- **Production:** a **self-hosted runner inside the secret signing environment**
  (`runs-on: [self-hosted, secure-signing]`), so the token, the network path to
  Vault, and the signing operation never touch shared infra.

## Security assessment

**What this design buys you**
- **Build/sign separation.** The public build has no keys and cannot sign. The
  signing credential (`VAULT_TOKEN`) and the operation live only in this private
  repo / secret environment.
- **Keys never leave Vault.** Vault Transit signs; only *public* keys and the
  token are present at sign time. A compromised runner cannot exfiltrate a
  private key.
- **Least-privilege signing token.** The Vault policy is scoped to sign + read
  the specific keys, so even a leaked `VAULT_TOKEN` cannot manage Vault or read
  key material.

**What it does NOT protect — and the controls for it**
- **You sign whatever the public build produced.** This protects the *key*, not
  *build integrity*: a compromised/poisoned public build would be faithfully
  signed. Controls:
  - **Human approval gate** — the `signing` GitHub Environment with required
    reviewers, so a person authorises *which run* is signed (not automatic).
  - **Provenance** — pin/verify the upstream commit, prefer reproducible builds
    and SLSA/build-provenance attestation; the workflow logs the source run +
    `sdk-nrf` revision being signed.
- **Self-hosted runner exposure.** A self-hosted runner that executes untrusted
  code is dangerous. Here it only runs *our* scripts over *data* (the unsigned
  binaries are never executed). Harden: ephemeral runners, no other workloads,
  network-restrict Vault to the runner.
- **Supply chain at sign time.** pip packages (imgtool, …) and the `sdk-nrf`
  helper scripts are pulled from the network. The helpers are pinned to a commit
  SHA; for a hardened setup also pin pip versions / vendor them, and mirror.
- **Token hygiene.** Scope `UPSTREAM_TOKEN` to the one public repo (Actions:Read,
  fine-grained); rotate `VAULT_TOKEN`; restrict who can run this workflow.

**Net:** strong protection of the signing key and a clean trust boundary, with
the residual risk being "the signer trusts the artifact" — mitigated by the
approval gate plus build provenance, not by this repo alone.
