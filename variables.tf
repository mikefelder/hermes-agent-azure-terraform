# =============================================================================
# Core / naming
# =============================================================================
variable "subscription_id" {
  type        = string
  description = "Azure subscription ID to deploy into. Set this in terraform.tfvars."
}

variable "prefix" {
  type        = string
  description = "Short lowercase prefix for resource names (letters/digits)."
  default     = "hermes"

  validation {
    condition     = can(regex("^[a-z][a-z0-9]{1,11}$", var.prefix))
    error_message = "prefix must be 2-12 chars, lowercase letters/digits, starting with a letter."
  }
}

variable "location" {
  type        = string
  description = "Azure region. Must offer the chosen Foundry model."
  default     = "eastus2"
}

variable "resource_group_name" {
  type        = string
  description = "Resource group to create."
  default     = "rg-hermes"
}

variable "tags" {
  type        = map(string)
  description = "Tags applied to all resources."
  default = {
    application = "hermes-agent"
    managed_by  = "terraform"
  }
}

# =============================================================================
# Microsoft Foundry (Azure AI Services) model
# =============================================================================
variable "model_name" {
  type        = string
  description = "Model/deployment name. Hermes auto-routes gpt-5.x to the Responses API by name."
  default     = "gpt-5.5"
}

variable "model_version" {
  type        = string
  description = "Model version for the deployment."
  default     = "2026-04-24"
}

variable "model_sku_name" {
  type        = string
  description = "Deployment SKU (GlobalStandard, Standard, DataZoneStandard, ...)."
  default     = "GlobalStandard"
}

variable "model_capacity" {
  type        = number
  description = "Deployment capacity in thousands of tokens-per-minute."
  default     = 50
}

variable "foundry_role_definition_names" {
  type        = list(string)
  description = <<-EOT
    Built-in RBAC roles granted to the container's managed identity on the
    Foundry resource for keyless inference. "Cognitive Services OpenAI User"
    covers gpt-5.x inference on the /openai/v1 endpoint. Add "Azure AI User"
    only if that (newer) role exists in your tenant.
  EOT
  default     = ["Cognitive Services OpenAI User"]
}

# =============================================================================
# Container image
# =============================================================================
variable "build_image_from_source" {
  type        = bool
  description = <<-EOT
    true  = build the cloned repo's Dockerfile with `az acr build` into a
            private ACR (self-contained, but the first build takes 20-40 min).
    false = pull the prebuilt public image (fast). Default.
  EOT
  default     = false
}

variable "public_image" {
  type        = string
  description = "Prebuilt image used when build_image_from_source = false."
  default     = "docker.io/nousresearch/hermes-agent:latest"
}

variable "image_tag" {
  type        = string
  description = "Tag used when building from source. Bump to force a rebuild."
  default     = "latest"
}

variable "source_context_path" {
  type        = string
  description = "Optional local Hermes repo root to use as the Docker build context instead of the remote repository."
  default     = ""
}

variable "hermes_source_repository" {
  type        = string
  description = "Hermes Agent Git repository used by ACR Tasks when building from source."
  default     = "https://github.com/NousResearch/hermes-agent.git"

  validation {
    condition     = can(regex("^https://github\\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(?:\\.git)?$", var.hermes_source_repository))
    error_message = "hermes_source_repository must be an HTTPS GitHub repository URL."
  }
}

variable "hermes_source_ref" {
  type        = string
  description = "Branch or tag of Hermes Agent to build. Pin a release tag for reproducible deployments."
  default     = "main"

  validation {
    condition     = can(regex("^[A-Za-z0-9][A-Za-z0-9._/-]{0,127}$", var.hermes_source_ref)) && !strcontains(var.hermes_source_ref, "..")
    error_message = "hermes_source_ref must be a safe branch or tag name."
  }
}

# =============================================================================
# Container App runtime
# =============================================================================
variable "container_cpu" {
  type        = number
  description = "vCPU for the Hermes container (Consumption allows up to 4)."
  default     = 2.0
}

variable "container_memory" {
  type        = string
  description = "Memory for the Hermes container (e.g. 4Gi)."
  default     = "4Gi"
}

variable "state_share_quota_gb" {
  type        = number
  description = "NFS Azure Files share size (GiB) for /opt/data. Premium FileStorage minimum is 100."
  default     = 100
}

variable "allowed_ingress_ips" {
  type        = list(string)
  description = "CIDRs allowed to reach the app ingress. Empty list = allow all."
  default     = []
}

variable "vnet_address_space" {
  type        = string
  description = "Address space for the Container Apps VNet."
  default     = "10.10.0.0/16"
}

variable "aca_subnet_prefix" {
  type        = string
  description = "Subnet CIDR for the Container Apps environment (/23 recommended)."
  default     = "10.10.0.0/23"
}

variable "pe_subnet_prefix" {
  type        = string
  description = "Subnet CIDR for the storage private endpoint."
  default     = "10.10.2.0/24"
}

# =============================================================================
# App / dashboard access (the connection info your macOS & iOS apps use)
# =============================================================================
variable "dashboard_username" {
  type        = string
  description = "Basic-auth username for the web/app gateway on port 9119."
  default     = "hermes"
}

variable "dashboard_password" {
  type        = string
  description = "Basic-auth password. Leave empty to auto-generate a strong one."
  default     = ""
  sensitive   = true
}

# =============================================================================
# Extra gateway environment (messaging platform config, etc.)
# =============================================================================
variable "gateway_env" {
  type        = map(string)
  description = <<-EOT
    Non-secret env vars passed to the gateway container, e.g.
    { TELEGRAM_ALLOWED_USERS = "123,456" }.
  EOT
  default     = {}
}

variable "gateway_secret_env" {
  type        = map(string)
  description = <<-EOT
    Secret env vars (stored as Container App secrets), e.g. messaging tokens:
    { TELEGRAM_BOT_TOKEN = "...", DISCORD_BOT_TOKEN = "..." }.
  EOT
  default     = {}
  sensitive   = true
}
