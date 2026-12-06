# Local Variables
locals {
  resource_group_name       = "${var.prefix}-rg"
  storage_account_name      = "${var.prefix}storage${var.suffix}"
  app_service_plan_name     = "${var.prefix}-app-service-plan-${var.suffix}"
  function_app_name         = "${var.prefix}-functionapp-${var.suffix}"
  log_analytics_name        = "${var.prefix}-log-analytics-${var.suffix}"
  application_insights_name = "${var.prefix}-insights-${var.suffix}"
  # The task hub of the Durable Functions extension: its queues, tables and blob containers in the storage account are named
  # after it
  task_hub_name = "${var.prefix}hub${var.suffix}"
  # The connection string the Functions host (AzureWebJobsStorage) and the Durable Functions extension use for the task hub
  storage_account_connection_string = "DefaultEndpointsProtocol=https;AccountName=${module.storage_account.name};AccountKey=${module.storage_account.primary_access_key};EndpointSuffix=core.windows.net;"
}

# Create a resource group
resource "azurerm_resource_group" "example" {
  location = var.location
  name     = local.resource_group_name
  tags     = var.tags
}

# Create the Log Analytics workspace that receives the logs and metrics of the resources and the telemetry of the function app
module "log_analytics" {
  source              = "./modules/log_analytics"
  name                = local.log_analytics_name
  resource_group_name = azurerm_resource_group.example.name
  location            = azurerm_resource_group.example.location
  tags                = var.tags
}

# Create the workspace-based Application Insights component that collects the function app's invocations, logs, exceptions, custom events and custom metrics
module "application_insights" {
  source              = "./modules/application_insights"
  name                = local.application_insights_name
  resource_group_name = azurerm_resource_group.example.name
  location            = azurerm_resource_group.example.location
  workspace_id        = module.log_analytics.id
  tags                = var.tags
}

# Create the storage account and the diagnostic settings of the account and of its blob, queue and table services: the
# task hub of the Durable Functions extension lives in the account, as queues, tables and blob containers that the
# extension creates itself when the host starts, and the Functions host also keeps its own data there
module "storage_account" {
  source                     = "./modules/storage_account"
  name                       = local.storage_account_name
  resource_group_name        = azurerm_resource_group.example.name
  location                   = azurerm_resource_group.example.location
  account_kind               = var.account_kind
  account_tier               = var.account_tier
  account_replication_type   = var.account_replication_type
  diagnostic_services        = ["blob", "queue", "table"]
  log_analytics_workspace_id = module.log_analytics.id
  diagnostic_setting_name    = var.diagnostic_settings_name
  tags                       = var.tags
}

# Create the App Service plan and its diagnostic setting
module "app_service_plan" {
  source                     = "./modules/app_service_plan"
  name                       = local.app_service_plan_name
  resource_group_name        = azurerm_resource_group.example.name
  location                   = azurerm_resource_group.example.location
  sku_name                   = var.sku_name
  os_type                    = var.os_type
  zone_balancing_enabled     = var.zone_balancing_enabled
  log_analytics_workspace_id = module.log_analytics.id
  diagnostic_setting_name    = var.diagnostic_settings_name
  metric_categories          = var.metric_categories
  tags                       = var.tags
}

# Create the function app and its diagnostic setting
module "function_app" {
  source                                 = "./modules/function_app"
  name                                   = local.function_app_name
  resource_group_name                    = azurerm_resource_group.example.name
  location                               = azurerm_resource_group.example.location
  service_plan_id                        = module.app_service_plan.id
  storage_account_name                   = module.storage_account.name
  storage_account_access_key             = module.storage_account.primary_access_key
  https_only                             = var.https_only
  public_network_access_enabled          = var.public_network_access_enabled
  always_on                              = var.always_on
  minimum_tls_version                    = var.minimum_tls_version
  application_insights_connection_string = module.application_insights.connection_string
  python_version                         = var.python_version
  identity_type                          = "SystemAssigned"
  log_analytics_workspace_id             = module.log_analytics.id
  diagnostic_setting_name                = var.diagnostic_settings_name
  log_categories                         = var.log_categories
  metric_categories                      = var.metric_categories
  tags                                   = var.tags

  app_settings = {
    FUNCTIONS_WORKER_RUNTIME = var.runtime_name
    # The remote build installs requirements.txt
    SCM_DO_BUILD_DURING_DEPLOYMENT = "true"
    ENABLE_ORYX_BUILD              = "true"
    # With telemetryMode set to OpenTelemetry in host.json, the Python worker sends the records of the function_app
    # logger, the exceptions it logs, the custom events and the custom metric to Application Insights
    PYTHON_APPLICATIONINSIGHTS_ENABLE_TELEMETRY = "true"
    PYTHON_APPLICATIONINSIGHTS_LOGGER_NAME      = "function_app"
    AzureWebJobsStorage                         = local.storage_account_connection_string
    TASK_HUB_NAME                               = local.task_hub_name
    TIMER_SCHEDULE                              = var.timer_schedule
  }
}
