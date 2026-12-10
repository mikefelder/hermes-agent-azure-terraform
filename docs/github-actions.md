# GitHub Actions deployment

## Current status

The inherited upstream workflows have been disabled: 48 in the application
fork and 2 in this repository. The fork-specific Azure regression workflow is
preserved. Azure OIDC identities and GitHub environments are configured.
No Terraform apply, application rollout, or state migration has been run.

**Deployments are blocked by `STATE_MIGRATED=false`.** The recovered local
state in the previous checkout remains authoritative. The existing backend
storage account does not permit the requested public network configuration;
authenticated Blob access from the workstation is blocked. Do not enable the
gate until an approved network path and migration have been completed.

## Manual operations

After these workflow changes are merged into `main`, open **Actions > Deploy
Hermes to Azure > Run workflow** in this repository:

| Operation | Behavior |
|---|---|
| `plan` | Validate and summarize infrastructure changes without applying them. Requires a migrated, reachable backend. |
| `infrastructure` | Create a fresh plan, wait for approval, then apply that exact plan with Blob lease locking. |
| `application-build` | Build and push a reviewed full fork SHA without deploying. Does not require state migration. |
| `application` | Build the reviewed fork SHA, wait for approval, deploy its digest, and verify its healthy running revision. Requires completed state migration. |

The application implementation lives in the fork's reusable
`deploy-azure.yml`, referenced by an immutable workflow commit SHA. Its source
input is separately pinned to the full commit being built. Both entry points
run here and share `azure-hermes-production` concurrency. Do not run a local
Terraform apply or a manual Azure image update alongside them.

Builds explicitly use `https://registry.npmjs.org/` and
`https://pypi.org/simple/` inside Docker. Existing dependency locks and base-image
digests are preserved; no internal package feed is required by these workflows.
Terraform does not need an npm package installation.

## Authentication and approvals

Four user-assigned managed identities in `tfstate-rg` use GitHub OIDC. No Azure
client secrets or ACR admin credentials are stored in GitHub.

| Environment | Identity | Scope |
|---|---|---|
| `azure-plan` | `github-hermes-plan` | Reader on the workload RG; Blob access and firewall management on backend storage. |
| `azure-production` | `github-hermes-production` | Contributor and RBAC administrator on the workload RG; backend access. Approval required. |
| `azure-build` | `github-hermes-build` | AcrPush on the existing registry only. |
| `azure-app-production` | `github-hermes-app-production` | Container Apps Contributor on the existing app only. Approval required. |

Federation subjects are
`repo:mikefelder/hermes-agent-azure-terraform:environment:<environment>`.
Environment deployment branches are restricted to `main`. The configured
reviewer is the repository owner; self-approval remains possible for this
single-operator repository.

Each environment has `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, and
`AZURE_SUBSCRIPTION_ID` variables. Repository variables identify the existing
ACR, Container App, resource group, state account/container, expected
`STATE_LINEAGE`, and migration gate. `TFVARS_JSON` is an environment secret in
both infrastructure environments, populated from the reconciled inputs. It
contains configuration and secret names, not runtime secret values, and pins
the existing Key Vault operator so CI cannot accidentally replace that role.

## Backend migration still required

1. Obtain an approved reachable backend path. The prepared network helper
   supports temporary IPv4 firewall rules on an Entra-only, default-deny public
   endpoint. Private-only storage requires a separately approved runner and
   network adaptation; do not weaken Azure policy to make the existing helper run.
2. Stop other Terraform operators and preserve a checksummed, mode-600 snapshot
   of the authoritative local state. Confirm the destination key is unused or
   contains the exact authoritative state; never overwrite an unrelated state.
3. Migrate from the checkout that actually owns the recovered state, using the
   backend settings in [backend.tf](../backend.tf). An empty checkout must not
   initialize and apply against the existing resources.
4. Compare lineage, serial, resource instances and outputs after migration.
   Keep the local backup, but retire local state as an active backend.
5. Update backend settings, network steps and identity scopes if the approved
   path changes. Only then set `STATE_MIGRATED=true` and run `plan` first.

The plan job checks recovered state before initialization. Full binary plans
are stored in the private state container under
`ci-plans/<run-id>/<attempt>/deployment.tfplan`, not GitHub artifacts. The apply
job verifies the plan's SHA-256 before using it. Values/raw state are not printed
in the review summary. Inspect the private full plan before approving changes
whose values require additional review.

Temporary runner-IP rules are removed after each job; pre-existing rules are
preserved. A force-cancelled or lost runner may need manual firewall-rule
cleanup. Applied plans are deleted; remove abandoned plans under `ci-plans/`
after cancelling/rejecting a run. After a failed apply, start a new complete run
to generate a fresh plan rather than reusing a stale artifact.

## Application ownership

Terraform owns infrastructure, managed identities, models, Tailscale, secrets
and gateway configuration. The application workflow owns the images of
`hermes` and `seed-config`; it updates them together while preserving other
containers, environment references, mounts and scale. Terraform ignores those
image fields to avoid reverting a release during the next infrastructure apply.

Existing input migration renames `build_image_from_source` to
`create_container_registry` and retires source-ref/context variables.
`image_tag` is only for initial creation, not subsequent releases. Removing the
old image-build null resource is state bookkeeping, not an Azure resource deletion.

Revision readiness is checked against the deployed image digest, not merely an
old healthy revision. A successful Azure revision does not replace a functional
model/tool-call and iOS/Tailscale verification; those still need access from the
tailnet after an approved deployment.

## Local validation

Before backend migration, run only backend-independent checks:

The model-config tests need the application's YAML adapter or PyYAML in an
isolated test environment. The public-feed authorization above is for these
Actions workflows; local dependency installation follows the operator's
approved-feed policy.

```bash
terraform init -backend=false -input=false -lockfile=readonly
terraform fmt -check
terraform validate
terraform test -filter=tests/model_deployments.tftest.hcl
python3 -m unittest discover -s tests -p 'test_*.py'
bash -n scripts/ci-state-network.sh
actionlint .github/workflows/deploy-azure.yml
```
