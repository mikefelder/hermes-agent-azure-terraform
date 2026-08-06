output "app_url" {
  description = "HTTPS endpoint. Point your macOS & iOS Hermes apps here (they connect over WebSocket to /hermes/api/ws)."
  value       = "https://${azurerm_container_app.hermes.ingress[0].fqdn}"
}

output "app_fqdn" {
  description = "Container App ingress FQDN."
  value       = azurerm_container_app.hermes.ingress[0].fqdn
}

output "dashboard_username" {
  description = "Basic-auth username for the app/web gateway."
  value       = var.dashboard_username
}

output "dashboard_password" {
  description = "Basic-auth password. Retrieve with: terraform output -raw dashboard_password"
  value       = local.dashboard_password
  sensitive   = true
}

output "foundry_endpoint" {
  description = "Microsoft Foundry account endpoint."
  value       = azurerm_cognitive_account.foundry.endpoint
}

output "foundry_base_url" {
  description = "OpenAI-style inference base URL Hermes uses (config.yaml model.base_url)."
  value       = local.foundry_base_url
}

output "model_deployment" {
  description = "Deployed model / deployment name (Hermes model.default)."
  value       = azurerm_cognitive_deployment.model.name
}

output "managed_identity_client_id" {
  description = "Client ID of the container's user-assigned managed identity."
  value       = azurerm_user_assigned_identity.hermes.client_id
}

output "container_image" {
  description = "Image the Container App runs."
  value       = local.container_image
}

output "next_steps" {
  description = "What to do after apply."
  value       = <<-EOT
    1. Get the app password:  terraform output -raw dashboard_password
    2. Open the app URL in a browser to confirm the login page loads:
         ${format("https://%s", azurerm_container_app.hermes.ingress[0].fqdn)}
    3. In the macOS / iOS Hermes app: connect to a remote gateway using
         Gateway URL:  ${format("https://%s", azurerm_container_app.hermes.ingress[0].fqdn)}
         Username:     ${var.dashboard_username}
         Password:     (from step 1)
    4. To enable a messaging platform (Telegram/Discord/Slack/...), set its
       token via -var 'gateway_secret_env={TELEGRAM_BOT_TOKEN="..."}' and re-apply.
    5. Tail logs:
         az containerapp logs show -n ${azurerm_container_app.hermes.name} -g ${azurerm_resource_group.hermes.name} --follow
  EOT
}
