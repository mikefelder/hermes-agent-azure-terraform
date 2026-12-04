mock_provider "azurerm" {
  mock_data "azurerm_client_config" {
    defaults = {
      tenant_id       = "00000000-0000-0000-0000-000000000001"
      subscription_id = "00000000-0000-0000-0000-000000000002"
      object_id       = "00000000-0000-0000-0000-000000000003"
    }
  }
}
mock_provider "random" {
  mock_resource "random_string" {
    defaults = {
      result = "test01"
    }
    override_during = plan
  }
}
mock_provider "null" {}

variables {
  model_name                   = "gpt-6.1-sol"
  model_version                = "2026-09-29"
  additional_model_deployments = {}
  create_container_registry    = false
  enable_tailscale             = false
  enable_api_server            = false
  enable_voice                 = false
  enable_public_ingress        = true
  allow_unrestricted_ingress   = false
  allowed_ingress_ips          = ["203.0.113.10/32"]
}

run "openai_only" {
  command = plan

  assert {
    condition     = azurerm_cognitive_deployment.model.model[0].name == "gpt-6.1-sol" && azurerm_cognitive_deployment.model.model[0].version == "2026-09-29"
    error_message = "The primary deployment must use the pinned GPT-6.1 Sol version."
  }

  assert {
    condition     = length(azurerm_cognitive_deployment.additional_models) == 0 && !contains(keys(azurerm_role_assignment.foundry_access), "Cognitive Services User")
    error_message = "OpenAI-only configurations must not add deployments or broaden inference roles."
  }

  assert {
    condition     = !azurerm_storage_account.hermes.allow_nested_items_to_be_public && !azurerm_storage_account.hermes.public_network_access_enabled
    error_message = "Storage must reject anonymous public access and public networking."
  }

  assert {
    condition     = jsonencode(azurerm_container_app.hermes.template[0].init_container[0].command) == jsonencode(["/opt/hermes/.venv/bin/python"])
    error_message = "The model-config init container must use Hermes' packaged Python and YAML adapter, not the bare build-helper interpreter."
  }
}

run "ci_preserves_operator_access" {
  command = plan

  variables {
    key_vault_operator_object_id = "00000000-0000-0000-0000-000000000004"
  }

  assert {
    condition     = azurerm_role_assignment.key_vault_secrets_officer.principal_id == "00000000-0000-0000-0000-000000000004"
    error_message = "CI must preserve the configured operator instead of granting its own identity secret access."
  }
}

run "kimi_alternative" {
  command = plan

  variables {
    additional_model_deployments = {
      "Kimi-K2.7-Code" = {
        format   = "MoonshotAI"
        version  = "2026-06-12"
        capacity = 50
      }
    }
  }

  assert {
    condition     = azurerm_cognitive_deployment.additional_models["Kimi-K2.7-Code"].model[0].format == "MoonshotAI" && azurerm_cognitive_deployment.additional_models["Kimi-K2.7-Code"].model[0].version == "2026-06-12"
    error_message = "The Kimi deployment must preserve its publisher and pinned version."
  }

  assert {
    condition     = azurerm_cognitive_deployment.additional_models["Kimi-K2.7-Code"].sku[0].name == "GlobalStandard" && azurerm_cognitive_deployment.additional_models["Kimi-K2.7-Code"].sku[0].capacity == 50
    error_message = "Kimi must use the verified GlobalStandard SKU and 50k TPM capacity."
  }

  assert {
    condition     = contains(keys(azurerm_role_assignment.foundry_access), "Cognitive Services User")
    error_message = "Moonshot inference must receive a supported managed-identity role."
  }

  assert {
    condition     = jsonencode(yamldecode(local.config_yaml).providers.azure-foundry.models) == jsonencode(["gpt-6.1-sol", "Kimi-K2.7-Code"])
    error_message = "Hermes must offer both deployed models in its Foundry picker."
  }
}

run "legacy_primary_override" {
  command = plan

  variables {
    model_name    = "gpt-5.5"
    model_version = "2026-04-24"
  }

  assert {
    condition     = azurerm_cognitive_deployment.model.name == "gpt-5.5" && yamldecode(local.config_yaml).model.default == "gpt-5.5"
    error_message = "Existing explicit primary-model configurations must remain supported."
  }
}

run "openai_alternative" {
  command = plan

  variables {
    additional_model_deployments = {
      "gpt-5.4-mini" = {
        format   = "OpenAI"
        version  = "2026-03-17"
        capacity = 50
      }
    }
  }

  assert {
    condition     = !contains(keys(azurerm_role_assignment.foundry_access), "Cognitive Services User")
    error_message = "Adding another OpenAI deployment must not broaden inference roles."
  }
}

run "voice_and_selectable_models" {
  command = plan

  variables {
    enable_tailscale           = true
    enable_api_server          = true
    enable_voice               = true
    tailscale_tailnet_dns_name = "example.ts.net"
    voice_source_dir           = "tests"
    additional_model_deployments = {
      "Kimi-K2.7-Code" = {
        format   = "MoonshotAI"
        version  = "2026-06-12"
        capacity = 50
      }
      "gpt-5.4-mini" = {
        format   = "OpenAI"
        version  = "2026-03-17"
        capacity = 50
      }
    }
  }

  assert {
    condition = toset(yamldecode(local.config_yaml).providers.azure-foundry.models) == toset([
      "gpt-6.1-sol", "Kimi-K2.7-Code", "gpt-5.4-mini"
    ])
    error_message = "The primary, coding, and voice models must all be selectable in Hermes."
  }

  assert {
    condition = length([
      for env in flatten([
        for container in azurerm_container_app.hermes.template[0].container :
        container.env if container.name == "voice"
      ]) : env if env.name == "VOICE_CHAT_DEPLOYMENT" && env.value == "gpt-5.4-mini"
    ]) == 1
    error_message = "The enabled voice sidecar must receive the GPT-5.4-mini deployment."
  }
}

run "duplicate_primary_rejected" {
  command = plan

  variables {
    additional_model_deployments = {
      "gpt-6.1-sol" = {
        format   = "OpenAI"
        version  = "2026-09-29"
        capacity = 50
      }
    }
  }

  expect_failures = [azurerm_cognitive_deployment.model]
}

run "invalid_capacity_rejected" {
  command = plan

  variables {
    additional_model_deployments = {
      "Kimi-K2.7-Code" = {
        format   = "MoonshotAI"
        version  = "2026-06-12"
        capacity = 0
      }
    }
  }

  expect_failures = [var.additional_model_deployments]
}
