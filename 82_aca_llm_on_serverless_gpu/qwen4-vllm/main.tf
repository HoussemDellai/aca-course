terraform {
  required_version = ">= 1.14"

  backend "local" {}

  required_providers {
    azapi = {
      source  = "Azure/azapi"
      version = "~> 2.14"
    }
    azurerm = {
      source  = "hashicorp/azurerm"
      version = "~> 5.16.0"
    }
    random = {
      source  = "hashicorp/random"
      version = "~> 3.7"
    }
  }
}

provider "azapi" {
  skip_provider_registration = true
}

provider "azurerm" {
  features {}
  resource_provider_registrations = "none"
}

variable "location" {
  description = "Azure region supporting the serverless NC24 A100 profile."
  type        = string
  default     = "swedencentral"
}

variable "resource_group_name" {
  description = "New resource group dedicated to the vLLM lab."
  type        = string
  default     = "rg-aca-qwen4-vllm"
}

locals {
  gpu_profile = "GPU-NC24-A100"
}

resource "azurerm_resource_group" "lab" {
  name     = var.resource_group_name
  location = var.location
}

resource "azurerm_virtual_network" "lab" {
  name                = "vnet-qwen4-vllm"
  location            = azurerm_resource_group.lab.location
  resource_group_name = azurerm_resource_group.lab.name
  address_space       = ["10.82.0.0/16"]
}

resource "azurerm_subnet" "aca" {
  name                 = "aca"
  resource_group_name  = azurerm_resource_group.lab.name
  virtual_network_name = azurerm_virtual_network.lab.name
  address_prefixes     = ["10.82.0.0/24"]

  delegation {
    name = "aca"
    service_delegation {
      name    = "Microsoft.App/environments"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

resource "azurerm_container_app_environment" "gpu" {
  name                     = "aca-env-qwen4-vllm"
  location                 = azurerm_resource_group.lab.location
  resource_group_name      = azurerm_resource_group.lab.name
  infrastructure_subnet_id = azurerm_subnet.aca.id
  logs_destination         = "azure-monitor"

  workload_profile {
    name                  = "Consumption"
    workload_profile_type = "Consumption"
  }

  workload_profile {
    name                  = local.gpu_profile
    workload_profile_type = "Consumption-GPU-NC24-A100"
  }
}
