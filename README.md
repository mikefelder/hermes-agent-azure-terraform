# Terraform IaC for running Hermes Agent on Azure

Terraform that runs the Hermes Agent container on **Azure Container Apps**, using
**Microsoft Foundry** models for inference via **keyless Entra ID** (managed
identity — no API keys stored). An optional **Tailscale Service** provides a
stable, private HTTPS endpoint for macOS and iOS without exposing Hermes to the
public internet.

This repository intentionally contains only Azure infrastructure and deployment
configuration. Hermes application source remains in
[`NousResearch/hermes-agent`](https://github.com/NousResearch/hermes-agent), so
upstream application updates can be consumed without merging infrastructure
changes into an application fork.

## What it provisions

| Resource | Purpose |
|----------|---------|
| Resource group | Container for everything below |
| User-assigned managed identity | Keyless auth to Foundry + ACR pull |
| Dedicated Key Vault | Runtime secrets referenced by the Container App through managed identity |
| Azure AI Services (Foundry) + model deployment | The LLM backend (e.g. `gpt-5.5`) |
| Role assignment | `Cognitive Services OpenAI User` on Foundry, scoped to the identity |
| Log Analytics workspace | Container logs |
| VNet + subnets | VNet-injected environment (required for keyless NFS) + a private-endpoint subnet |
| Premium FileStorage account + NFS share | Durable, keyless `/opt/data` (config, sessions, memory, SQLite) |
| Private endpoint + private DNS zone | Reaches the NFS share privately (service endpoints are not honored for NFS) |
| Container Apps environment + Hermes app | Runs `gateway run` with the web/app server on port 9119 |
| (optional) Tailscale sidecar | Advertises a stable `svc:hermes` HTTPS endpoint over the tailnet using userspace networking |
| (optional) Container Registry | Only when building the cloned repo from source |

The gateway runs the messaging gateway **and** the web server that the native
apps connect to (WebSocket at `/hermes/api/ws`), behind HTTPS basic auth.

## Prerequisites

- [Terraform](https://developer.hashicorp.com/terraform/downloads) >= 1.6
- [TFLint](https://github.com/terraform-linters/tflint) >= 0.46
- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli), logged in: `az login`
- Rights to create resources and assign roles in the subscription
- Foundry model quota in the target region (check with `az cognitiveservices usage list -l <region>`)
- For private access: a [Tailscale](https://tailscale.com/) tailnet, admin rights
  to configure its policy and credentials, and Tailscale installed and signed
  in on each macOS or iOS client

## Terraform state

The root module uses a partial `azurerm` backend with Microsoft Entra ID
authentication. The environment-specific storage account and resource group are
supplied during `terraform init`; the nonsecret container and state key are
fixed in `backend.tf`. The state storage must be provisioned outside this root
module because Terraform cannot safely create the storage account that holds
its own state.

Use a dedicated, standard-namespace `StorageV2` account and private `tfstate`
container with these controls:

- Shared-key access disabled; authenticate through Microsoft Entra ID only.
- HTTPS-only traffic and TLS 1.2 or newer.
- Blob versioning plus blob and container soft delete enabled.
- Public network access disabled, or restricted to approved operator and CI
  networks when a private endpoint is not yet available.
- A resource lock on the state storage account.
- `Storage Blob Data Contributor` assigned at container scope to each operator
  or CI workload identity that runs Terraform.

Set backend authentication and coordinates in the environment. None of these
values are secrets, but keeping them outside source lets environments use
separate state stores:

```bash
export ARM_SUBSCRIPTION_ID="00000000-0000-0000-0000-000000000000"
export ARM_TENANT_ID="00000000-0000-0000-0000-000000000000"
export ARM_USE_AZUREAD=true
export ARM_USE_CLI=true

terraform init \
  -backend-config="resource_group_name=rg-terraform-state" \
  -backend-config="storage_account_name=replacewithstateaccount"
```

For CI, use workload identity federation instead of Azure CLI authentication
and set the backend's documented OIDC environment variables. Never use a
storage access key, SAS token, client secret, or backend credential in a
checked-in file or command-line argument.

### Migrate existing local state

Migration writes remote state. Before running it, stop all other Terraform
operations, confirm the target container is empty, and make an ignored local
backup:

```bash
cp terraform.tfstate "terraform.tfstate.$(date +%Y%m%d%H%M%S).backup"

terraform init -migrate-state \
  -backend-config="resource_group_name=rg-terraform-state" \
  -backend-config="storage_account_name=replacewithstateaccount"
```

Accept the migration prompt only after verifying the destination coordinates.
Then run `terraform state list` and compare it with the backup before planning.
Keep the backup until a reviewed remote-state plan shows no unexpected creates,
replacements, or deletes. Azure Blob leases provide state locking; do not use
`-lock=false` to bypass an active lock.

## Deploy

### 1. Configure Terraform

```bash
git clone https://github.com/mikefelder/hermes-agent-azure.git
cd hermes-agent-azure
cp terraform.tfvars.example terraform.tfvars
# Export ARM_SUBSCRIPTION_ID as described above and review region/model settings.
# Initialize the backend as described in "Terraform state" above.
```

### 2. Bootstrap the dedicated Key Vault

Secret values are never accepted as Terraform variables or managed as
`azurerm_key_vault_secret` resources, so they do not enter new Terraform state.
Create the vault and the current operator's `Key Vault Secrets Officer` role
first through a reviewed targeted plan:

```bash
terraform plan \
  -target=azurerm_role_assignment.key_vault_secrets_officer \
  -out=key-vault-bootstrap.tfplan
terraform apply key-vault-bootstrap.tfplan

KEY_VAULT_NAME="$(terraform output -raw key_vault_name)"
```

Role assignments can take several minutes to propagate. Populate these required
secrets using an approved secret-management workflow:

| Secret name | Purpose |
|---|---|
| `hermes-dashboard-password` | Dashboard basic-auth password |
| `hermes-dashboard-signing-secret` | Dashboard session-signing secret |

For an interactive one-time bootstrap, this pattern keeps literal values out of
shell history. The Azure CLI operation changes Key Vault and should be reviewed
before it is run:

```bash
read -rsp "Dashboard password: " DASHBOARD_PASSWORD && printf '\n'
az keyvault secret set \
  --vault-name "$KEY_VAULT_NAME" \
  --name hermes-dashboard-password \
  --value "$DASHBOARD_PASSWORD" \
  --output none
unset DASHBOARD_PASSWORD

DASHBOARD_SIGNING_SECRET="$(openssl rand -hex 48)"
az keyvault secret set \
  --vault-name "$KEY_VAULT_NAME" \
  --name hermes-dashboard-signing-secret \
  --value "$DASHBOARD_SIGNING_SECRET" \
  --output none
unset DASHBOARD_SIGNING_SECRET
```

The vault uses RBAC, purge protection, and a 90-day soft-delete retention
period. It currently permits public network access so Azure Container Apps can
resolve references. Restricting it to private connectivity requires a Key Vault
private endpoint and DNS integration in a later hardening change.

### 3. Configure Tailscale private access

Tailscale is optional, but it is the recommended client-access path. The
Container App runs the official Tailscale image in userspace mode, so it does
not require `/dev/net/tun`, privileged mode, or additional Linux capabilities.
Each Container Apps revision registers an ephemeral, tagged node and advertises
the stable `svc:hermes` Service. The Service address therefore remains stable
when Azure replaces a revision.

#### 3.1 Add the tag and access policy

Open [Access controls](https://login.tailscale.com/admin/acls) in the Tailscale
admin console and merge the following entries into the existing tailnet policy.
Do not replace existing groups, grants, tag owners, or auto-approvers. Replace
`you@example.com` with the Tailscale login that may administer the Hermes tag:

```json
{
  "tagOwners": {
    "tag:hermes": ["you@example.com"]
  },
  "autoApprovers": {
    "services": {
      "svc:hermes": ["tag:hermes"]
    }
  },
  "grants": [
    {
      "src": ["you@example.com"],
      "dst": ["svc:hermes"],
      "ip": ["tcp:443"]
    }
  ]
}
```

For multiple users, define a group such as `group:hermes-users` in the policy
and use that group as the grant's `src`. Keep port `443` as the only permitted
destination unless another protocol is deliberately added. Save the policy and
resolve any validation errors before continuing.

#### 3.2 Create the Tailscale Service

1. Open [Services](https://login.tailscale.com/admin/services).
2. Select **Advertise**, then **Define a Service**.
3. Set the Service name to `hermes`. This creates `svc:hermes`.
4. Add endpoint `tcp:443`.
5. Optionally assign a descriptive service tag, then select **Add service**.

The service receives a stable MagicDNS name of the form
`hermes.<tailnet-name>.ts.net` and stable TailVIPs. Record the exact DNS suffix
shown by Tailscale; it becomes `tailscale_tailnet_dns_name` below.

#### 3.3 Create the OAuth credential

1. Open [Trust credentials](https://login.tailscale.com/admin/settings/trust-credentials).
2. Select **Credential**, then **OAuth**.
3. Grant the `auth_keys` scope and authorize only `tag:hermes` for that scope.
4. Generate the credential.
5. Record the client secret immediately. Tailscale displays it only once. The
   Container App does not require the client ID for this authentication mode.

The OAuth secret is intentionally used instead of a reusable auth key. The
Tailscale container exchanges it for ephemeral, tagged node credentials at
startup. Do not put the OAuth secret in `terraform.tfvars`, shell arguments,
source control, or Terraform-managed resources.

Store it in the dedicated Azure Key Vault using an interactive prompt:

```bash
read -rsp "Tailscale OAuth client secret: " TAILSCALE_OAUTH_SECRET && printf '\n'
printf '%s' "$TAILSCALE_OAUTH_SECRET" | az keyvault secret set \
  --vault-name "$KEY_VAULT_NAME" \
  --name tailscale-oauth-client-secret \
  --file /dev/stdin \
  --encoding utf-8 \
  --output none
unset TAILSCALE_OAUTH_SECRET
```

Revoking the OAuth credential prevents future revisions from joining but does
not remove an already connected node immediately. Revoke the credential and
remove active Hermes nodes from the Tailscale **Machines** page when responding
to a credential compromise.

#### 3.4 Enable the staged rollout

Set the following in `terraform.tfvars`. Keep the existing restricted ACA
ingress enabled for this first rollout so it remains a recovery path:

```hcl
enable_tailscale           = true
enable_public_ingress      = true
tailscale_service_name     = "hermes"
tailscale_tailnet_dns_name = "example-tailnet.ts.net" # use the suffix shown by Tailscale
tailscale_tag              = "tag:hermes"

# This is a Key Vault secret name, not the secret value.
tailscale_oauth_client_secret_name = "tailscale-oauth-client-secret"

allowed_ingress_ips        = ["203.0.113.10/32"] # temporary recovery path
allow_unrestricted_ingress = false
```

The Tailscale image is pinned by digest in Terraform. Update that digest only
after reviewing and verifying a specific upstream Tailscale release.

### 4. Plan and deploy the complete stack

Do not continue until every configured Key Vault secret exists. During the
Tailscale migration, retain one or more restricted IPv4 CIDRs:

```hcl
allowed_ingress_ips = ["203.0.113.10/32"] # replace with an approved public IP
```

An intentionally public deployment must opt in with
`allow_unrestricted_ingress = true` and leave `allowed_ingress_ips = []`.

Run local checks before creating a plan:

```bash
terraform fmt -check
terraform validate
tflint --init
tflint
```

Always save and review a plan before applying it. Investigate every replacement
or deletion; do not use `-auto-approve` for this stack:

```bash
terraform plan -out=hermes.tfplan
terraform show hermes.tfplan
terraform apply hermes.tfplan
```

After apply:

```bash
terraform output next_steps
```

Then in the macOS / iOS Hermes app, connect to a remote gateway with the
`app_url`, the `dashboard_username`, and the dashboard password from the
approved secret-management workflow.

### 5. Verify Tailscale and remove public ingress

1. Install Tailscale on each macOS or iOS client and sign in to the tailnet.
2. In the Tailscale **Services** page, open `hermes` and verify its state is
   **Connected** with an active service host. The `autoApprovers` policy should
   approve it automatically. If it remains **Pending approval**, select the
   pending host and approve it manually after confirming it has `tag:hermes`.
3. Read the preferred URL and test both HTTPS and the Hermes client:

```bash
terraform output -raw tailscale_service_url
curl --silent --show-error --output /dev/null --write-out '%{http_code}\n' \
  "$(terraform output -raw tailscale_service_url)"
```

An HTTP `401` from the unauthenticated `curl` request is acceptable because it
confirms that Tailscale routing and Hermes basic authentication are active. A
DNS, timeout, or TLS error is not. Then connect the Hermes macOS or iOS app to
the same URL with the configured dashboard credentials and confirm its
WebSocket connection works.

Only after browser and native-client verification, disable the Azure endpoint:

```hcl
enable_tailscale           = true
enable_public_ingress      = false
allowed_ingress_ips        = []
allow_unrestricted_ingress = false
```

Run the formatting, validation, saved-plan review, and apply workflow again.
The plan should remove only the Container App ingress configuration and create
a new revision with Hermes bound to `127.0.0.1:9119`; it must not replace the
Container App or durable storage. Confirm the ACA FQDN is null and the
Tailscale URL still works:

```bash
terraform output app_fqdn
terraform output -raw app_url
```

## Image options

- **Default (`build_image_from_source = false`)** — pulls the public
  `nousresearch/hermes-agent` image pinned to a verified SHA-256 manifest
  digest. Fast; no ACR. Update `public_image` deliberately to adopt a new
  release.
- **Build from upstream (`build_image_from_source = true`)** — runs
  `az acr build` against `hermes_source_repository#hermes_source_ref` and pushes
  the result to a private ACR. `hermes_source_ref` must be a v-prefixed release
  tag or full commit SHA, and `image_tag` cannot be `latest`. Set
  `source_context_path` to a local Hermes checkout only when testing application
  changes. The first build takes ~20-40 min (SQLite, Node, Playwright). Changing
  either immutable version input creates a new Container Apps revision.

To update Hermes, verify the upstream release and image digest, change the
immutable input in `terraform.tfvars`, and run the validation and saved-plan
workflow above. Do not replace a pinned version with `main` or `latest`.

## Add a messaging platform

Map the environment variable to a Key Vault secret name in `terraform.tfvars`:

```hcl
gateway_secret_names = {
  TELEGRAM_BOT_TOKEN = "telegram-bot-token"
}
```

Populate `telegram-bot-token` in Key Vault through the approved secret workflow,
then run and review a new Terraform plan. Terraform stores only the versionless
Key Vault URI; Container Apps retrieves the current secret version through its
managed identity. See the Hermes documentation for each platform's required
environment variables.

## Secret migration

Existing local state and backups created before the Key Vault migration contain
the old dashboard credentials. After the Key Vault references are deployed and
verified:

1. Rotate the dashboard password and signing secret in Key Vault.
2. Confirm the Container App resolves the new versions and authentication works.
3. Complete the encrypted remote-state migration described above.
4. Retain local state backups only until the remote state and a no-surprise plan
   are verified, then dispose of local copies according to your secret-handling
   policy.

## Verify and operate

After apply, confirm the active revision is healthy before discarding the saved
plan or state backup:

```bash
terraform output app_url
az containerapp revision list \
  --name "$(terraform output -raw container_app_name)" \
  --resource-group "$(terraform output -raw resource_group_name)" \
  --output table
az containerapp logs show \
  --name "$(terraform output -raw container_app_name)" \
  --resource-group "$(terraform output -raw resource_group_name)" \
  --follow
```

If names differ from the defaults, obtain them from the reviewed plan or Azure
resource group rather than guessing. Log output can contain application data;
handle and retain it according to the same policy as other operational data.

## Rollback

Rollback is a new reviewed Terraform change, not a manual state edit. Revert
the offending configuration or restore the previously pinned image/source
version in version control, then run `terraform fmt -check`, `terraform
validate`, and a fresh saved plan. Apply only after the plan shows the expected
in-place update and no unintended replacement or deletion.

Do not copy an old state file over remote state, use `terraform state rm`, or
select an older Container Apps revision behind Terraform's back. For a failed
state migration, stop all Terraform activity and follow the migration backup
procedure in this README before taking recovery action.

## Notes & limits

- **Single replica** (`min = max = 1`): the gateway owns a shared SQLite state
  directory, so exactly one instance runs. No scale-to-zero (keeps messaging
  and app connections alive).
- **Durable keyless state**: because the subscription's Azure Policy disables
  storage-account keys, persistence uses a Premium FileStorage **NFS** share
  (keyless) mounted at `/opt/data`. NFS from Container Apps requires a
  **VNet-injected environment** and a **private endpoint** (service-endpoint
  firewall rules are not honored for the NFS data path), plus a private DNS
  zone so `<account>.file.core.windows.net` resolves to the private IP. The
  init container seeds `config.yaml` only if missing, so restarts preserve
  sessions, memory, and the SQLite DB.
- **Foundry authentication**: local key authentication is disabled explicitly.
  The Container App uses its user-assigned managed identity and the declared
  Foundry RBAC roles; API keys are not a supported fallback.
- **Tailscale identity**: the sidecar uses an OAuth credential to create an
  ephemeral `tag:hermes` node per revision. No Tailscale state is shared across
  revisions. `svc:hermes` supplies the stable client endpoint and automatically
  provisions tailnet HTTPS for the local `127.0.0.1:9119` proxy.
- **Ingress policy**: while `enable_public_ingress = true`, at least one valid
  IPv4 CIDR is required unless unrestricted access is explicitly enabled. Set
  `enable_public_ingress = false` only with Tailscale enabled; Terraform then
  requires the CIDR list to be empty and binds Hermes to loopback.
- **External dependency**: Tailscale access depends on the Tailscale control
  plane and clients being connected to the tailnet. Keep Hermes basic auth as
  defense in depth, and test iOS VPN coexistence with any other required VPN.
- **Foundry roles**: the default grants `Cognitive Services OpenAI User` (the
  correct role for gpt-5.x inference). Add `Azure AI User` to
  `foundry_role_definition_names` only if that role exists in your tenant.
- **GPT-5 / o-series models**: Hermes auto-routes these to the Responses API by
  name, so the default `gpt-5.5` works without changing `api_mode`. Newer
  `gpt-5.6-*` variants are also available set `model_name` / `model_version`
  to switch.

