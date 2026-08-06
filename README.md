# Terraform IaC for running Hermes Agent on Azure

Terraform that runs the Hermes Agent container on **Azure Container Apps**, using
**Microsoft Foundry** models for inference via **keyless Entra ID** (managed
identity no API keys stored). Your macOS & iOS Hermes apps connect to the
container's HTTPS endpoint.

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
| Azure AI Services (Foundry) + model deployment | The LLM backend (e.g. `gpt-5.5`) |
| Role assignment | `Cognitive Services OpenAI User` on Foundry, scoped to the identity |
| Log Analytics workspace | Container logs |
| VNet + subnets | VNet-injected environment (required for keyless NFS) + a private-endpoint subnet |
| Premium FileStorage account + NFS share | Durable, keyless `/opt/data` (config, sessions, memory, SQLite) |
| Private endpoint + private DNS zone | Reaches the NFS share privately (service endpoints are not honored for NFS) |
| Container Apps environment + Hermes app | Runs `gateway run` with the web/app server on port 9119; ingress locked to your IP |
| (optional) Container Registry | Only when building the cloned repo from source |

The gateway runs the messaging gateway **and** the web server that the native
apps connect to (WebSocket at `/hermes/api/ws`), behind HTTPS basic auth.

## Prerequisites

- [Terraform](https://developer.hashicorp.com/terraform/downloads) >= 1.6
- [Azure CLI](https://learn.microsoft.com/cli/azure/install-azure-cli), logged in: `az login`
- Rights to create resources and assign roles in the subscription
- Foundry model quota in the target region (check with `az cognitiveservices usage list -l <region>`)
## Deploy

```bash
git clone https://github.com/mikefelder/hermes-agent-azure.git
cd hermes-agent-azure
cp terraform.tfvars.example terraform.tfvars
# Set subscription_id and review region/model settings in terraform.tfvars.
terraform init
terraform plan
terraform apply
```

After apply:

```bash
terraform output next_steps
terraform output -raw dashboard_password
```

Then in the macOS / iOS Hermes app, connect to a remote gateway with the
`app_url`, the `dashboard_username`, and the password above.

## Image options

- **Default (`build_image_from_source = false`)** pulls the public
  `nousresearch/hermes-agent` image. Fast; no ACR.
- **Build from upstream (`build_image_from_source = true`)** runs
  `az acr build` against `hermes_source_repository#hermes_source_ref` and pushes
  the result to a private ACR. Pin `hermes_source_ref` to a release tag for a
  reproducible deployment. Set `source_context_path` to a local Hermes checkout
  only when testing application changes. The first build takes ~20-40 min
  (SQLite, Node, Playwright). Bump `image_tag` to rebuild after source updates.

## Add a messaging platform

Pass the platform token as a secret and re-apply:

```bash
terraform apply -var 'gateway_secret_env={TELEGRAM_BOT_TOKEN="123:abc"}'
```

Tokens are stored as Container App secrets and injected as environment
variables. See the Hermes docs for each platform's required variables.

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
- **Ingress lock**: `allowed_ingress_ips` restricts the public endpoint (any
  Allow rule denies all other sources). Default is a single `/32`; set it to
  `[]` to allow all, or add CIDRs. Plan to front this with Tailscale / a
  proper gateway later.
- **Foundry roles**: the default grants `Cognitive Services OpenAI User` (the
  correct role for gpt-5.x inference). Add `Azure AI User` to
  `foundry_role_definition_names` only if that role exists in your tenant.
- **GPT-5 / o-series models**: Hermes auto-routes these to the Responses API by
  name, so the default `gpt-5.5` works without changing `api_mode`. Newer
  `gpt-5.6-*` variants are also available set `model_name` / `model_version`
  to switch.

