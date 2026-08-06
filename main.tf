data "azurerm_client_config" "current" {}

resource "random_string" "suffix" {
  length  = 6
  lower   = true
  upper   = false
  numeric = true
  special = false
}

# Fallback dashboard password + a stable secret for session signing.
resource "random_password" "dashboard_password" {
  length  = 24
  special = false
}

resource "random_password" "dashboard_secret" {
  length  = 48
  special = false
}

locals {
  suffix = random_string.suffix.result

  # Foundry custom subdomain — required for Entra ID token auth. Drives the
  # OpenAI-style inference host used by Hermes' azure-foundry provider.
  foundry_name     = "${var.prefix}-foundry-${local.suffix}"
  foundry_base_url = "https://${local.foundry_name}.openai.azure.com/openai/v1"

  acr_name     = "${var.prefix}acr${local.suffix}"
  storage_name = "${var.prefix}st${local.suffix}"

  # Named ingress allow rules (adding any Allow rule denies all other sources).
  ingress_allow = { for i, cidr in var.allowed_ingress_ips : "allow-${i}" => cidr }

  build_context = var.source_context_path != "" ? abspath(var.source_context_path) : "${var.hermes_source_repository}#${var.hermes_source_ref}"

  container_image = var.build_image_from_source ? "${azurerm_container_registry.hermes[0].login_server}/hermes-agent:${var.image_tag}" : var.public_image

  dashboard_password = var.dashboard_password != "" ? var.dashboard_password : random_password.dashboard_password.result

  # Rendered gateway config, seeded into the container by an init container.
  config_yaml = templatefile("${path.module}/templates/config.yaml.tftpl", {
    base_url   = local.foundry_base_url
    model_name = var.model_name
  })

  # Non-secret environment for the gateway container.
  base_env = concat([
    { name = "HERMES_UID", value = "10000" },
    { name = "HERMES_GID", value = "10000" },
    { name = "HERMES_DASHBOARD", value = "1" },
    { name = "HERMES_DASHBOARD_HOST", value = "0.0.0.0" },
    { name = "HERMES_DASHBOARD_PORT", value = "9119" },
    { name = "HERMES_DASHBOARD_BASIC_AUTH_USERNAME", value = var.dashboard_username },
    { name = "AZURE_FOUNDRY_BASE_URL", value = local.foundry_base_url },
    # Makes DefaultAzureCredential select this user-assigned managed identity.
    { name = "AZURE_CLIENT_ID", value = azurerm_user_assigned_identity.hermes.client_id },
    ], [
    for k, v in var.gateway_env : { name = k, value = v }
  ])

  # Secret env values, keyed by env var name.
  secret_defs = merge(
    {
      HERMES_DASHBOARD_BASIC_AUTH_PASSWORD = local.dashboard_password
      HERMES_DASHBOARD_BASIC_AUTH_SECRET   = random_password.dashboard_secret.result
    },
    var.gateway_secret_env,
  )

  # Container App secret store: secret-name => value.
  container_secrets = {
    for name, val in local.secret_defs : lower(replace(name, "_", "-")) => val
  }

  # Env entries that reference the secrets above.
  secret_env = [
    for name, val in local.secret_defs : {
      name        = name
      secret_name = lower(replace(name, "_", "-"))
    }
  ]

  container_env = concat(
    [for e in local.base_env : { name = e.name, value = e.value, secret_name = null }],
    [for e in local.secret_env : { name = e.name, value = null, secret_name = e.secret_name }],
  )
}

# =============================================================================
# Resource group
# =============================================================================
resource "azurerm_resource_group" "hermes" {
  name     = var.resource_group_name
  location = var.location
  tags     = var.tags
}

# =============================================================================
# Managed identity (keyless auth to Foundry + ACR pull)
# =============================================================================
resource "azurerm_user_assigned_identity" "hermes" {
  name                = "${var.prefix}-id"
  resource_group_name = azurerm_resource_group.hermes.name
  location            = azurerm_resource_group.hermes.location
  tags                = var.tags
}

# =============================================================================
# Microsoft Foundry (Azure AI Services) + model deployment
# =============================================================================
resource "azurerm_cognitive_account" "foundry" {
  name                          = local.foundry_name
  resource_group_name           = azurerm_resource_group.hermes.name
  location                      = azurerm_resource_group.hermes.location
  kind                          = "AIServices"
  sku_name                      = "S0"
  custom_subdomain_name         = local.foundry_name
  public_network_access_enabled = true
  tags                          = var.tags
}

resource "azurerm_cognitive_deployment" "model" {
  name                 = var.model_name
  cognitive_account_id = azurerm_cognitive_account.foundry.id

  model {
    format  = "OpenAI"
    name    = var.model_name
    version = var.model_version
  }

  sku {
    name     = var.model_sku_name
    capacity = var.model_capacity
  }
}

# Grant the container's managed identity keyless inference on the Foundry
# resource. DefaultAzureCredential (managed identity) mints a fresh token per
# request — no API keys are stored anywhere.
resource "azurerm_role_assignment" "foundry_access" {
  for_each = toset(var.foundry_role_definition_names)

  scope                = azurerm_cognitive_account.foundry.id
  role_definition_name = each.value
  principal_id         = azurerm_user_assigned_identity.hermes.principal_id
}

# =============================================================================
# Container registry (only when building the cloned repo from source)
# =============================================================================
resource "azurerm_container_registry" "hermes" {
  count = var.build_image_from_source ? 1 : 0

  name                = local.acr_name
  resource_group_name = azurerm_resource_group.hermes.name
  location            = azurerm_resource_group.hermes.location
  sku                 = "Basic"
  admin_enabled       = false
  tags                = var.tags
}

resource "azurerm_role_assignment" "acr_pull" {
  count = var.build_image_from_source ? 1 : 0

  scope                = azurerm_container_registry.hermes[0].id
  role_definition_name = "AcrPull"
  principal_id         = azurerm_user_assigned_identity.hermes.principal_id
}

# Build + push the repo's Dockerfile in the cloud via ACR Tasks. Requires the
# Azure CLI logged in with push rights. Re-runs when image_tag changes.
resource "null_resource" "image_build" {
  count = var.build_image_from_source ? 1 : 0

  triggers = {
    acr            = azurerm_container_registry.hermes[0].name
    image_tag      = var.image_tag
    source_context = local.build_context
    source_version = var.source_context_path != "" ? filemd5("${local.build_context}/Dockerfile") : var.hermes_source_ref
  }

  provisioner "local-exec" {
    command = "az acr build --registry ${azurerm_container_registry.hermes[0].name} --image hermes-agent:${var.image_tag} --file Dockerfile ${local.build_context}"
  }

  depends_on = [azurerm_container_registry.hermes]
}

# =============================================================================
# Observability
# =============================================================================
resource "azurerm_log_analytics_workspace" "hermes" {
  name                = "${var.prefix}-law"
  resource_group_name = azurerm_resource_group.hermes.name
  location            = azurerm_resource_group.hermes.location
  sku                 = "PerGB2018"
  retention_in_days   = 30
  tags                = var.tags
}

# =============================================================================
# Networking (VNet-injected environment required for keyless NFS storage)
# =============================================================================
resource "azurerm_virtual_network" "hermes" {
  name                = "${var.prefix}-vnet"
  resource_group_name = azurerm_resource_group.hermes.name
  location            = azurerm_resource_group.hermes.location
  address_space       = [var.vnet_address_space]
  tags                = var.tags
}

resource "azurerm_subnet" "aca" {
  name                 = "aca-infra"
  resource_group_name  = azurerm_resource_group.hermes.name
  virtual_network_name = azurerm_virtual_network.hermes.name
  address_prefixes     = [var.aca_subnet_prefix]
  service_endpoints    = ["Microsoft.Storage"]

  delegation {
    name = "aca"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

# Dedicated subnet for the storage private endpoint (cannot live in the
# delegated Container Apps subnet).
resource "azurerm_subnet" "pe" {
  name                              = "pe"
  resource_group_name               = azurerm_resource_group.hermes.name
  virtual_network_name              = azurerm_virtual_network.hermes.name
  address_prefixes                  = [var.pe_subnet_prefix]
  private_endpoint_network_policies = "Disabled"
}

# =============================================================================
# Persistent state — Premium FileStorage NFS share mounted at /opt/data
# =============================================================================
# NFS is keyless (satisfies the org's no-shared-key policy). The account is
# firewalled to the Container Apps subnet; the share is created via the
# management plane (storage_account_id) so no data-plane key is needed.
resource "azurerm_storage_account" "hermes" {
  name                          = local.storage_name
  resource_group_name           = azurerm_resource_group.hermes.name
  location                      = azurerm_resource_group.hermes.location
  account_kind                  = "FileStorage"
  account_tier                  = "Premium"
  account_replication_type      = "LRS"
  https_traffic_only_enabled    = false # NFS 4.1 does not use TLS
  shared_access_key_enabled     = false # policy: keyless only
  public_network_access_enabled = true
  min_tls_version               = "TLS1_2"
  tags                          = var.tags
}

resource "azurerm_storage_share" "data" {
  name               = "hermes-data"
  storage_account_id = azurerm_storage_account.hermes.id
  enabled_protocol   = "NFS"
  quota              = var.state_share_quota_gb
}

resource "azurerm_storage_account_network_rules" "hermes" {
  storage_account_id         = azurerm_storage_account.hermes.id
  default_action             = "Deny"
  virtual_network_subnet_ids = [azurerm_subnet.aca.id]
  bypass                     = ["AzureServices"]

  depends_on = [azurerm_storage_share.data]
}

# NFS Azure Files from Container Apps requires a private endpoint (service
# endpoints are not honored for the NFS data path). The private DNS zone makes
# <account>.file.core.windows.net resolve to the endpoint's private IP inside
# the VNet.
resource "azurerm_private_dns_zone" "file" {
  name                = "privatelink.file.core.windows.net"
  resource_group_name = azurerm_resource_group.hermes.name
  tags                = var.tags
}

resource "azurerm_private_dns_zone_virtual_network_link" "file" {
  name                  = "hermes-file"
  resource_group_name   = azurerm_resource_group.hermes.name
  private_dns_zone_name = azurerm_private_dns_zone.file.name
  virtual_network_id    = azurerm_virtual_network.hermes.id
  registration_enabled  = false
  tags                  = var.tags
}

resource "azurerm_private_endpoint" "storage_file" {
  name                = "${var.prefix}-pe-file"
  resource_group_name = azurerm_resource_group.hermes.name
  location            = azurerm_resource_group.hermes.location
  subnet_id           = azurerm_subnet.pe.id

  private_service_connection {
    name                           = "file"
    private_connection_resource_id = azurerm_storage_account.hermes.id
    subresource_names              = ["file"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "file"
    private_dns_zone_ids = [azurerm_private_dns_zone.file.id]
  }

  tags = var.tags
}

# =============================================================================
# Container Apps environment
# =============================================================================
resource "azurerm_container_app_environment" "hermes" {
  name                       = "${var.prefix}-cae"
  resource_group_name        = azurerm_resource_group.hermes.name
  location                   = azurerm_resource_group.hermes.location
  log_analytics_workspace_id = azurerm_log_analytics_workspace.hermes.id
  infrastructure_subnet_id   = azurerm_subnet.aca.id
  tags                       = var.tags

  workload_profile {
    name                  = "Consumption"
    workload_profile_type = "Consumption"
  }
}

resource "azurerm_container_app_environment_storage" "data" {
  name                         = "hermes-data"
  container_app_environment_id = azurerm_container_app_environment.hermes.id
  nfs_server_url               = "${azurerm_storage_account.hermes.name}.file.core.windows.net"
  share_name                   = "/${azurerm_storage_account.hermes.name}/${azurerm_storage_share.data.name}"
  access_mode                  = "ReadWrite"
}

# =============================================================================
# Hermes container app
# =============================================================================
resource "azurerm_container_app" "hermes" {
  name                         = "${var.prefix}-app"
  resource_group_name          = azurerm_resource_group.hermes.name
  container_app_environment_id = azurerm_container_app_environment.hermes.id
  revision_mode                = "Single"
  workload_profile_name        = "Consumption"
  tags                         = var.tags

  identity {
    type         = "UserAssigned"
    identity_ids = [azurerm_user_assigned_identity.hermes.id]
  }

  dynamic "registry" {
    for_each = var.build_image_from_source ? [1] : []
    content {
      server   = azurerm_container_registry.hermes[0].login_server
      identity = azurerm_user_assigned_identity.hermes.id
    }
  }

  dynamic "secret" {
    for_each = local.container_secrets
    content {
      name  = secret.key
      value = secret.value
    }
  }

  template {
    # Stateful gateway on a shared SQLite DB: never run two replicas against
    # the same data dir, and don't scale to zero (drops messaging + app
    # connections).
    min_replicas = 1
    max_replicas = 1

    # Seed config.yaml into the persistent volume on first boot only, so a
    # restart never clobbers runtime state written by the gateway.
    init_container {
      name    = "seed-config"
      image   = local.container_image
      cpu     = 0.25
      memory  = "0.5Gi"
      command = ["/bin/sh", "-c"]
      args    = ["[ -f /opt/data/config.yaml ] || printf '%s' \"$HERMES_CONFIG_YAML\" > /opt/data/config.yaml"]

      env {
        name  = "HERMES_CONFIG_YAML"
        value = local.config_yaml
      }

      volume_mounts {
        name = "data"
        path = "/opt/data"
      }
    }

    container {
      name   = "hermes"
      image  = local.container_image
      cpu    = var.container_cpu
      memory = var.container_memory

      # Keep the image ENTRYPOINT (/init, s6-overlay). Only override CMD so the
      # container runs the supervised messaging gateway + web server.
      args = ["gateway", "run"]

      dynamic "env" {
        for_each = local.container_env
        content {
          name        = env.value.name
          value       = env.value.value
          secret_name = env.value.secret_name
        }
      }

      volume_mounts {
        name = "data"
        path = "/opt/data"
      }
    }

    volume {
      name         = "data"
      storage_type = "NfsAzureFile"
      storage_name = azurerm_container_app_environment_storage.data.name
    }
  }

  ingress {
    external_enabled = true
    target_port      = 9119
    transport        = "auto"

    dynamic "ip_security_restriction" {
      for_each = local.ingress_allow
      content {
        name             = ip_security_restriction.key
        action           = "Allow"
        ip_address_range = ip_security_restriction.value
      }
    }

    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }

  depends_on = [
    azurerm_role_assignment.foundry_access,
    azurerm_role_assignment.acr_pull,
    azurerm_private_endpoint.storage_file,
    azurerm_private_dns_zone_virtual_network_link.file,
    null_resource.image_build,
  ]
}
