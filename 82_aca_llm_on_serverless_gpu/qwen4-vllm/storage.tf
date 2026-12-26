resource "azurerm_storage_account" "models" {
  name                            = "qwen4${substr(sha256(azurerm_resource_group.lab.id), 0, 16)}"
  resource_group_name             = azurerm_resource_group.lab.name
  location                        = azurerm_resource_group.lab.location
  account_kind                    = "FileStorage"
  account_tier                    = "Premium"
  account_replication_type        = "LRS"
  allow_nested_items_to_be_public = false
  shared_access_key_enabled       = false
  https_traffic_only_enabled      = true
  public_network_access           = "Disabled"

  network_rules {
    default_action             = "Deny"
    bypass                     = ["None"]
    ip_rules                   = []
    virtual_network_subnet_ids = []
  }
}

# Private endpoints cannot use the delegated ACA subnet.
resource "azurerm_subnet" "files" {
  name                            = "private-endpoints"
  resource_group_name             = azurerm_resource_group.lab.name
  virtual_network_name            = azurerm_virtual_network.lab.name
  address_prefixes                = ["10.82.1.0/27"]
  default_outbound_access_enabled = false
}

resource "azurerm_private_dns_zone" "files" {
  name                = "privatelink.file.core.windows.net"
  resource_group_name = azurerm_resource_group.lab.name
}

resource "azurerm_private_dns_zone_virtual_network_link" "files" {
  name                 = "qwen4-cache"
  private_dns_zone_id  = azurerm_private_dns_zone.files.id
  virtual_network_id   = azurerm_virtual_network.lab.id
  registration_enabled = false
}

resource "azurerm_private_endpoint" "files" {
  name                = "pe-qwen4-cache"
  resource_group_name = azurerm_resource_group.lab.name
  location            = azurerm_resource_group.lab.location
  subnet_id           = azurerm_subnet.files.id

  private_service_connection {
    name                           = "qwen4-cache"
    private_connection_resource_id = azurerm_storage_account.models.id
    subresource_names              = ["file"]
    is_manual_connection           = false
  }

  private_dns_zone_group {
    name                 = "files"
    private_dns_zone_ids = [azurerm_private_dns_zone.files.id]
  }
}

# ACA cannot mount encrypted NFS. Leave secure transfer required for other protocols.
resource "azapi_update_resource" "nfs" {
  type        = "Microsoft.Storage/storageAccounts/fileServices@2026-09-01"
  resource_id = "${azurerm_storage_account.models.id}/fileServices/default"
  body = {
    properties = {
      protocolSettings = {
        nfs = { encryptionInTransit = { required = false } }
      }
    }
  }
}

resource "azurerm_storage_share" "models" {
  name               = "models"
  storage_account_id = azurerm_storage_account.models.id
  enabled_protocol   = "NFS"
  quota              = 128

  depends_on = [azapi_update_resource.nfs]
}

resource "azurerm_container_app_environment_storage" "models" {
  name                         = "qwen4-cache"
  container_app_environment_id = azurerm_container_app_environment.gpu.id
  nfs_server_url               = azurerm_storage_account.models.primary_file_host
  share_name                   = "/${azurerm_storage_account.models.name}/${azurerm_storage_share.models.name}"
  access_mode                  = "ReadWrite"

  depends_on = [azurerm_private_endpoint.files, azurerm_private_dns_zone_virtual_network_link.files]
}
