# Hermes Agent Azure Remediation Plan

## Status

**Complete**

This document tracks remediation of the Terraform and documentation review findings for the `hermes-agent-azure` repository. No Azure resource changes, Terraform state migration, `terraform plan`, or `terraform apply` may run until explicitly approved.

## Goals

- Protect Terraform state and secret material.
- Make public access intentional and accurately documented.
- Remove unsafe shell interpolation from the image build workflow.
- Make Hermes image deployments reproducible and observable by Terraform.
- Enforce keyless Microsoft Foundry authentication.
- Reject invalid input before Azure deployment.
- Simplify the Terraform dependency graph.
- Keep application source in `NousResearch/hermes-agent` and infrastructure in this repository.

## Constraints

- Preserve the currently deployed resources and existing local state.
- Never recreate or destroy resources to recover from migration errors.
- Source Azure subscription context from `ARM_SUBSCRIPTION_ID`; do not hardcode it.
- Run `terraform validate` before any `terraform plan`.
- Require explicit approval before state migration, `terraform plan`, `terraform apply`, Azure CLI changes, or other operations that can modify remote state.
- Keep unrelated repository changes out of remediation commits.

## Work Items

| ID | Priority | Status | Remediation | Acceptance criteria |
|---|---|---|---|---|
| REM-001 | High | Complete | Configure a secure Azure Storage backend and document local-to-remote state migration. | Backend uses Entra ID, state storage prerequisites and RBAC are documented, local state migration is explicit and reversible, state files remain ignored, and no secrets are committed. |
| REM-002 | High | Complete | Replace raw messaging secret values with Azure Key Vault references. | `gateway_secret_names` accepts only Key Vault secret names; Container Apps resolves versionless references with the user-assigned identity; required RBAC is explicit; dashboard credentials are populated out of band and never enter new Terraform state. |
| REM-003 | High | Complete | Make ingress access secure by default and align documentation. | A deployment cannot silently expose ingress to all IPv4 addresses; CIDRs are validated; README and examples describe the exact default and the explicit opt-in for public access. |
| REM-004 | High | Complete | Harden or remove the Terraform-driven ACR image build command. | No user-controlled value is directly interpolated into a shell command; paths with spaces work; Docker tags are validated; build failures are deterministic; unnecessary `null_resource` dependency behavior is removed. |
| REM-005 | Medium | Complete | Pin application source and images to immutable versions. | Public image supports a digest or immutable release tag; source builds use a release tag or commit SHA; changing the version creates a new Container Apps revision; floating `latest` and `main` are not production defaults. |
| REM-006 | Medium | Complete | Explicitly disable Foundry local authentication. | `local_auth_enabled = false` is declared and keyless Entra ID behavior is documented and validated. |
| REM-007 | Medium | Complete | Add Terraform input validation and cross-variable checks. | Invalid CIDRs, overlapping/out-of-range subnets, unsupported CPU-memory pairs, undersized NFS quota, invalid image tags, invalid environment names, and normalized secret-name collisions fail before Azure deployment. |
| REM-008 | Low | Complete | Remove redundant dependencies and unused declarations. | Implicit dependencies replace redundant `depends_on`; unused data, variables, locals, and outputs are removed; required ordering remains explicit only where no reference exists. |
| REM-009 | Medium | Complete | Update operational documentation. | README covers backend initialization, state migration, Key Vault setup, image updates, ingress exposure, validation, rollback, log inspection, and the requirement to run plan before apply without placing secrets on command lines. |
| REM-010 | Medium | Complete | Complete static and executable validation. | `terraform fmt -check`, `terraform init -backend=false`, `terraform validate`, `terraform providers lock`, `tflint`, and repository secret/state checks pass. A reviewed `terraform plan` is offered separately and only run with approval using `ARM_SUBSCRIPTION_ID`. |
| REM-011 | High | Complete | Add private Tailscale Service access with a staged public-ingress shutdown. | Terraform provides a digest-pinned userspace sidecar, ephemeral tagged identity, Key Vault-backed OAuth credential, stable Service output, health probes, and fail-safe ingress transition; README documents Tailscale administration, rollout, verification, and shutdown. |

## Execution Order

### Phase 1: Local safety and deterministic configuration

1. REM-006: enforce Foundry keyless authentication.
2. REM-003: secure ingress defaults and CIDR validation.
3. REM-005: pin image/source versions.
4. REM-004: harden the image build path.
5. REM-007 and REM-008: complete validation and dependency cleanup.
6. Run local formatting and validation after each focused edit.

### Phase 2: State and secret architecture

1. REM-001: add partial Azure backend configuration and migration documentation.
2. REM-002: add Key Vault references and identity RBAC.
3. Do not migrate state or create backend/Key Vault resources without explicit approval.
4. Validate locally with the backend disabled until backend parameters are confirmed.

### Phase 3: Documentation and final verification

1. REM-009: align README and examples with the implemented behavior.
2. REM-010: run static checks and review the complete diff.
3. Request explicit approval before `terraform plan`.
4. Review the plan for replacement or destructive actions before any apply is considered.

## Validation Evidence

Record each command and result as work progresses.

| Check | Result |
|---|---|
| Baseline working tree | Clean before this plan was added |
| Existing `terraform fmt -check` | Passed during review |
| Existing `terraform validate` | Passed during review |
| State files ignored | Confirmed during review |
| `.terraform.lock.hcl` tracked | Confirmed during review |
| REM-001 `terraform fmt -check` | Passed |
| REM-001 `terraform init -backend=false` | Passed; no backend initialized or migrated |
| REM-001 `terraform validate` | Passed |
| REM-001 state/backend ignore checks | Passed; no state, backend config, or credentials tracked |
| REM-001 backend migration | Deferred; explicit approval and backend coordinates required |
| REM-002 `terraform fmt -check` | Passed |
| REM-002 `terraform init -backend=false` | Passed; no backend initialized or migrated |
| REM-002 `terraform validate` | Passed without warnings |
| REM-002 secret-value source scan | Passed; no managed secret values or `azurerm_key_vault_secret` resources in configuration |
| REM-002 Azure changes | Not run; dedicated vault bootstrap, secret population, plan, and apply require separate approval |
| REM-003 `terraform fmt -check` | Passed |
| REM-003 `terraform init -backend=false` | Passed |
| REM-003 `terraform validate` | Passed without warnings |
| REM-003 Azure changes | Not run; plan and apply require separate approval |
| REM-007 `terraform validate` | Passed after replacing unavailable `cidrcontains` with portable IPv4 range arithmetic |
| REM-008 dependency audit | Passed; both remaining explicit dependency blocks encode ordering that property references do not imply |
| REM-008 declaration audit | Passed; no unused data sources, variables, locals, or outputs found |
| REM-009 documentation review | Passed; operator flow now covers local checks, saved-plan review, immutable updates, verification, logs, and rollback boundaries |
| Final `terraform fmt -check` | Passed |
| Final `terraform init -backend=false` | Passed; no backend initialized or migrated |
| Final `terraform validate` | Passed without warnings |
| Final `terraform providers lock` | Passed for `darwin_arm64` and `linux_amd64`; lockfile updated with CI checksums |
| Final `git diff --check` and VS Code diagnostics | Passed |
| Final repository secret/state/floating-version checks | Passed; local state/tfvars/backend files ignored and none tracked |
| TFLint v0.64.0 with AzureRM ruleset v0.32.0 | Passed after adding `prevent_destroy` to Key Vault, storage account, and NFS share |
| `terraform plan` | Not run; approval and `ARM_SUBSCRIPTION_ID` required |
| REM-011 Terraform validation and TFLint | Passed; sidecar, probes, `EmptyDir`, Key Vault reference, conditional ingress, and outputs are valid with AzureRM v4.81.0 |
| REM-011 documentation review | Passed; Tailscale tag, OAuth, Service, policy, Key Vault, staged rollout, verification, and ingress shutdown are documented |

## Decisions Needed Before Phase 2

- Backend resource names and Azure region.
- Whether to use an existing state storage account or bootstrap a dedicated one outside this root module.
- Identity or operator group that receives state-blob access.
- Key Vault private-endpoint and DNS design for a future public-network-access hardening change.

## Change Log

- 2026-08-06: Initial remediation tracker created from the Terraform and documentation review.
- 2026-08-06: REM-001 started; partial Entra-authenticated Azure Storage backend and migration guidance added. No state migration performed.
- 2026-08-06: REM-001 completed locally. Provider and backend now share `ARM_SUBSCRIPTION_ID`; formatting, backend-disabled initialization, validation, and state hygiene checks passed.
- 2026-08-06: REM-002 started with a dedicated RBAC-enabled Key Vault design. Secret values are populated out of band and are not managed by Terraform.
- 2026-08-06: REM-002 completed locally. Dedicated vault, least-privilege RBAC, versionless Container App references, staged bootstrap guidance, and legacy credential-rotation guidance added; no Azure changes executed.
- 2026-08-06: REM-003 started; ingress now requires valid IPv4 allow rules or an explicit unrestricted-access opt-in.
- 2026-08-06: REM-003 completed locally; CIDR validation, fail-closed preconditions, explicit unrestricted opt-in, and aligned documentation passed validation.
- 2026-08-06: REM-004 started; hardening the ACR Tasks local provisioner and removing redundant dependencies.
- 2026-08-06: REM-004 completed locally; dynamic build inputs now pass through a quoted environment, Bash strict mode and CLI checks make failures deterministic, tags are validated, and redundant ordering was removed.
- 2026-08-06: REM-005 started; verified Hermes v2026.8.3 in Git and its Docker manifest digest before pinning defaults.
- 2026-08-06: REM-005 completed locally; public pulls require a SHA-256 digest, source builds default to an immutable release, and floating production inputs are rejected.
- 2026-08-06: REM-006 started; Foundry local authentication is being disabled explicitly to enforce the existing managed-identity path.
- 2026-08-06: REM-006 completed locally; Foundry local authentication is explicitly disabled and the managed-identity-only contract is documented.
- 2026-08-06: REM-007 started; adding hard validation for compute, storage, networking, environment, and secret-name contracts.
- 2026-08-06: REM-007 completed locally; invalid compute, quota, CIDR, subnet, environment, and normalized secret combinations now fail validation or resource preconditions.
- 2026-08-06: REM-008 completed locally; all remaining explicit dependencies are required for control-plane or runtime readiness, and no dead declarations were found.
- 2026-08-06: REM-009 completed locally; operational documentation now covers pre-plan checks, saved-plan review, immutable updates, health/log verification, and Terraform-controlled rollback.
- 2026-08-06: REM-010 local checks passed except `tflint`, which is not installed. No plan, backend migration, Azure CLI mutation, or apply was run.
- 2026-08-06: REM-010 completed locally. TFLint v0.64.0 and AzureRM ruleset v0.32.0 passed after protecting durable resources from accidental destruction; all remediation items are complete.
- 2026-08-06: REM-011 completed locally. Added a digest-pinned Tailscale userspace sidecar with an ephemeral tagged identity and stable `svc:hermes` endpoint, plus complete Tailscale admin and staged migration documentation. No plan, apply, Tailscale mutation, or Azure mutation was run.
