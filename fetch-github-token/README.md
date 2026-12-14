# <!--name-->Get Ephemeral GitHub Token from CI Vault<!--/name-->

[![usages](https://img.shields.io/badge/usages-white?logo=githubactions&logoColor=blue)](https://github.com/search?q=elastic%2Fci-gh-actions%2Ffetch-github-token+%28path%3A.github%2Fworkflows+OR+path%3A**%2Faction.yml+OR+path%3A**%2Faction.yaml%29&type=code)
[![test-fetch_token](https://github.com/elastic/ci-gh-actions/actions/workflows/test-fetch_token.yml/badge.svg?branch=main)](https://github.com/elastic/ci-gh-actions/actions/workflows/test-fetch_token.yml)

> **Note:** Some sections of this documentation are automatically generated with the retrieved content from 'action.yml'. Please do not manually edit content between HTML comment markers.

<!--description-->
Fetch an ephemeral GitHub token from Vault using OIDC authentication
<!--/description-->
## Inputs
<!--inputs-->
| Name                | Description                                                                                                                                                                                                                                                                                                                                                    | Required | Default |
|---------------------|----------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------|----------|---------|
| `vault-instance`    | Vault instance to connect to (ci-prod or ci-dev)                                                                                                                                                                                                                                                                                                               | `true`   | ` `     |
| `vault-role`        | Vault role to assume for GitHub token retrieval. If not provided, it will be generated based on the workflow ref of the GH Action. IMPORTANT: This must be used when providing a wildcard in the filename on the workflow_ref of the TokenPolicy resource.                                                                                                     | `false`  | ` `     |
| `skip-token-revoke` | If true, skip revoking the GitHub token on exit. If false, revocation runs only when Vault issued a lease for the secret read (non-empty lease_id); an empty lease_id means the token is cached and revocation is skipped so other consumer workflows that might rely on it do not break. In that case a workflow notice explains that revocation was skipped. | `false`  | `true`  |
<!--/inputs-->
## Outputs
<!--outputs-->
| Name    | Description                           |
|---------|---------------------------------------|
| `token` | GitHub App installation access token. |
<!--/outputs-->
## Usage
<!--usage action="elastic/ci-gh-actions**" version="env:VERSION"-->
```yaml
permissions:
  id-token: write
steps:
  - uses: elastic/ci-gh-actions/fetch-github-token@v1
    id: fetch-token
    with:
      vault-instance: "ci-prod"

  - uses: ..
    with:
      github-token: ${{ steps.fetch-token.outputs.token }}
```
<!--/usage-->

## Development

### Building

Build the action for distribution:

```bash
npm run build
```

### Pre-commit Hook

A pre-commit hook automatically rebuilds the action. Set up with:

```bash
npm install
```

### Updating the Vault version

The "Install Vault CLI" step of [`action.yml`](action.yml) installs the Vault CLI
pinned by version (`VAULT_VERSION`) and by the SHA-256 of each zip (`VAULT_SHA256`,
one per OS and architecture). The step fails if the download doesn't match, so the
version and the four hashes have to change together. Nothing bumps them
automatically: Renovate doesn't manage this version.

1. Download `vault_<version>_SHA256SUMS` and `vault_<version>_SHA256SUMS.sig` from
   `https://releases.hashicorp.com/vault/<version>/`.
2. Import the HashiCorp Security key by its full fingerprint (gpg rejects any other
   key), and check that it shows the same fingerprint,
   `C874 011F 0AB4 0511 0D02 1055 3436 5D94 72D7 468F`:

   ```bash
   gpg --keyserver hkps://keyserver.ubuntu.com --recv-keys C874011F0AB405110D02105534365D9472D7468F
   gpg --fingerprint C874011F0AB405110D02105534365D9472D7468F
   ```

3. Verify the signature, and stop if it isn't a good one:

   ```bash
   gpg --verify vault_<version>_SHA256SUMS.sig vault_<version>_SHA256SUMS
   ```

4. Copy the hashes of `vault_<version>_linux_amd64.zip`, `vault_<version>_linux_arm64.zip`,
   `vault_<version>_darwin_amd64.zip` and `vault_<version>_darwin_arm64.zip` into the
   `case "${VAULT_OS}_${VAULT_ARCH}"` of the same step in `action.yml`.
5. Run `npm test`. The test of the step swaps the pinned hashes for the digest of a
   fake archive, so it doesn't check your hashes: it checks that a wrong hash still
   fails the step.
6. Run the `test-fetch_token` workflow on your branch (`workflow_dispatch`): it runs
   the action end to end on Linux and macOS, with the real download. It doesn't run
   on pull requests.
