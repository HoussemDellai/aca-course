terraform {
  required_version = ">= 1.14"

  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 4.58.0, < 6.0"
    }
  }
}

provider "azurerm" {
  use_cli = true
  features {}
}

variable "resource_group_name" {
  description = "Resource group containing the existing serverless GPU environment."
  type        = string
}

variable "environment_name" {
  description = "Existing Container Apps environment with a GPU-NC24-A100 profile."
  type        = string
  default     = "aca-env-gpu-llm"
}

variable "cache_storage_name" {
  description = "Existing read/write NfsAzureFile environment storage for the approximately 49 GB model cache."
  type        = string
}

data "azurerm_container_app_environment" "gpu" {
  name                = var.environment_name
  resource_group_name = var.resource_group_name
}

resource "azurerm_container_app" "aca_qwen_4_35b_a100" {
  container_app_environment_id = data.azurerm_container_app_environment.gpu.id
  name                         = "qwen-4-35b-a100"
  resource_group_name          = var.resource_group_name
  revision_mode                = "Single"
  workload_profile_name        = "GPU-NC24-A100"

  ingress {
    allow_insecure_connections = false
    external_enabled           = true
    target_port                = 8000
    transport                  = "auto"

    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }

  template {
    min_replicas                     = 0
    max_replicas                     = 1
    polling_interval_in_seconds      = 30
    cooldown_period_in_seconds       = 1800
    termination_grace_period_seconds = 30

    volume {
      name         = "model-cache"
      storage_type = "NfsAzureFile"
      storage_name = var.cache_storage_name
    }

    container {
      # b13043 includes Qwen4 support; CUDA 12 supports the A100 (SM80).
      image  = "ghcr.io/ggml-org/llama.cpp:server-cuda@sha256:6bbf1bd33f7f5e12bbeb6d6f08c1df30367bb03727521bc222e286ee083eb5e3"
      name   = "qwen4-35b-a3b"
      cpu    = 8
      memory = "112Gi"

      args = [
        "--hf-repo", "ggml-org/Qwen4-35B-A3B-GGUF:Q8_0",
        "--alias", "Qwen/Qwen4-35B-A3B",
        "--n-gpu-layers", "all",
        "--ctx-size", "32768",
        "--parallel", "2",
        "--threads", "8",
        "--threads-batch", "8",
        "--min-p", "0.0",
        "--lazy-mode", "off",
        "--jinja",
        "--host", "0.0.0.0",
        "--port", "8000"
      ]

      env {
        name  = "LLAMA_CACHE"
        value = "/models/qwen4"
      }

      volume_mounts {
        name = "model-cache"
        path = "/models"
      }

      startup_probe {
        path                    = "/health"
        transport               = "HTTP"
        port                    = 8000
        failure_count_threshold = 80
        initial_delay           = 60
        interval_seconds        = 30
        timeout                 = 10
      }

      liveness_probe {
        path                    = "/health"
        transport               = "HTTP"
        port                    = 8000
        failure_count_threshold = 4
        initial_delay           = 30
        interval_seconds        = 30
        timeout                 = 10
      }

      readiness_probe {
        path                    = "/health"
        transport               = "HTTP"
        port                    = 8000
        failure_count_threshold = 4
        initial_delay           = 10
        interval_seconds        = 15
        timeout                 = 10
      }
    }

    http_scale_rule {
      name                = "http-scale"
      concurrent_requests = 2
    }
  }
}

output "aca_qwen_4_35b_a100_url" {
  value = "https://${azurerm_container_app.aca_qwen_4_35b_a100.ingress[0].fqdn}"
}
