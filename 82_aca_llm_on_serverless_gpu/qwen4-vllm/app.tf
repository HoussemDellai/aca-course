variable "client_ipv4" {
  description = "Public IPv4 of the client allowed to reach vLLM, without a CIDR suffix."
  type        = string
  sensitive   = true

  validation {
    condition     = can(cidrnetmask("${var.client_ipv4}/32"))
    error_message = "Specify one IPv4 address, not a network range."
  }
}

locals {
  model_revision = "c93e56b88723044caa5fb44d752795e41f7a0cc8"
}

resource "random_password" "api_key" {
  length  = 48
  special = false
}

resource "azurerm_container_app" "qwen4" {
  name                         = "qwen-4-35b-vllm-a100"
  resource_group_name          = azurerm_resource_group.lab.name
  container_app_environment_id = azurerm_container_app_environment.gpu.id
  workload_profile_name        = local.gpu_profile
  revision_mode                = "Single"

  secret {
    name  = "vllm-api-key"
    value = random_password.api_key.result
  }

  ingress {
    external_enabled           = true
    allow_insecure_connections = false
    target_port                = 8000
    transport                  = "auto"

    # vLLM's API key does not cover auxiliary routes or prevent GPU wakeups.
    ip_security_restriction {
      name             = "client"
      action           = "Allow"
      ip_address_range = "${var.client_ipv4}/32"
    }

    traffic_weight {
      latest_revision = true
      percentage      = 100
    }
  }

  template {
    min_replicas               = 0
    max_replicas               = 1
    cooldown_period_in_seconds = 300

    http_scale_rule {
      name                = "http-scale"
      concurrent_requests = 1
    }

    volume {
      name          = "model-cache"
      storage_type  = "NfsAzureFile"
      storage_name  = azurerm_container_app_environment_storage.models.name
      mount_options = "nconnect=4"
    }

    container {
      name   = "vllm"
      image  = "docker.io/vllm/vllm-openai:v0.36.0-x86_64@sha256:c2e25b009b8319d13555ef770547208444d6d5d8ab6eed6ef407871863a32ec1"
      cpu    = 8
      memory = "112Gi"

      args = [
        "Qwen/Qwen4-35B-A3B",
        "--revision", local.model_revision,
        "--tokenizer-revision", local.model_revision,
        "--code-revision", local.model_revision,
        "--trust-remote-code",
        "--host", "0.0.0.0",
        "--port", "8000",
        "--tensor-parallel-size", "1",
        # A100 (SM80) cannot use the recipe's FP8 indexer or NVFP4 cache.
        "--dtype", "bfloat16",
        "--kv-cache-dtype", "bfloat16",
        "--attention-config", jsonencode({ indexer_kv_dtype = "bf16" }),
        "--engram-config", jsonencode({ cpu_offload = true, dp_shared_memory = false }),
        "--safetensors-load-strategy", "eager",
        "--gpu-memory-utilization", "0.94",
        "--max-model-len", "8192",
        "--max-num-seqs", "1",
        "--max-num-batched-tokens", "1024",
        "--enable-chunked-prefill",
        "--enable-prefix-caching",
        "--enforce-eager",
        "--disable-flashinfer-autotune",
        "--limit-mm-per-prompt", jsonencode({ image = 1, video = 0 }),
        "--mm-processor-kwargs", jsonencode({ size = { shortest_edge = 65536, longest_edge = 524288 } }),
        # Only inline data URLs; an empty domain list would allow arbitrary downloads.
        "--allowed-media-domains", "media.invalid",
        "--enable-auto-tool-choice",
        "--tool-call-parser", "qwen4",
        "--reasoning-parser", "qwen4"
      ]

      env {
        name        = "VLLM_API_KEY"
        secret_name = "vllm-api-key"
      }

      env {
        name  = "VLLM_ENGINE_READY_TIMEOUT_S"
        value = "3600"
      }

      env {
        name  = "HF_HOME"
        value = "/models/huggingface"
      }

      env {
        name  = "HF_HUB_DOWNLOAD_TIMEOUT"
        value = "180"
      }

      volume_mounts {
        name = "model-cache"
        path = "/models"
      }

      startup_probe {
        transport               = "HTTP"
        path                    = "/health"
        port                    = 8000
        initial_delay           = 60
        interval_seconds        = 30
        failure_count_threshold = 120
        timeout                 = 10
      }

      readiness_probe {
        transport               = "HTTP"
        path                    = "/health"
        port                    = 8000
        interval_seconds        = 15
        failure_count_threshold = 4
        timeout                 = 10
      }

      liveness_probe {
        transport               = "HTTP"
        path                    = "/health"
        port                    = 8000
        interval_seconds        = 30
        failure_count_threshold = 4
        timeout                 = 10
      }
    }
  }
}

output "url" {
  description = "HTTPS endpoint; use /v1 for the OpenAI-compatible API."
  value       = "https://${azurerm_container_app.qwen4.ingress[0].fqdn}"
}
