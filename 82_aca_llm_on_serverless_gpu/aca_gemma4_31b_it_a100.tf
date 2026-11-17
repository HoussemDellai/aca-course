resource "azurerm_container_app" "aca_gemma4_31b_it_a100" {
  container_app_environment_id = azurerm_container_app_environment.aca_environment.id
  name                         = "gemma-4-31b-it-a100"
  resource_group_name          = azurerm_resource_group.rg.name
  revision_mode                = "Single"
  workload_profile_name        = "GPU-NC24-A100" # "GPU-NC8as-T4"

  ingress {
    allow_insecure_connections = true
    client_certificate_mode    = "ignore"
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
    revision_suffix                  = ""

    container {
      image  = "vllm/vllm-openai:v0.33.0"
      name   = "gemma4-31b-it"
      cpu    = 8      # 24      # 4
      memory = "64Gi" # "16Gi" # "220Gi" # "32Gi"

      # src: https://docs.vllm.ai/projects/recipes/en/latest/Google/Gemma4.html#pip-nvidia-cuda
      args = [
        "--model", "google/gemma-4-31B-it",
        "--tensor-parallel-size", "1",
        "--max-model-len", "32768",
        "--gpu-memory-utilization", "0.93",
        "--max-num-seqs", "16",
        "--max-cudagraph-capture-size", "16",
        "--enable-prefix-caching",
        "--async-scheduling",
        "--limit-mm-per-prompt", jsonencode({ image = 4, video = 0 }),
        "--enable-auto-tool-choice",
        "--tool-call-parser", "gemma4",
        "--reasoning-parser", "gemma4",
        "--chat-template", "examples/tool_chat_template_gemma4.jinja",
        "--default-chat-template-kwargs", jsonencode({ enable_thinking = true }),
        "--host", "0.0.0.0",
        "--port", "8000"
      ]

      startup_probe {
        path                    = "/health"
        transport               = "HTTP"
        port                    = 8000
        failure_count_threshold = 60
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

      # # Optional: HF token if needed for gated models
      # env {
      #   name  = "HF_TOKEN"
      #   value = ""
      # }
    }

    http_scale_rule {
      name                = "http-scale"
      concurrent_requests = 2
    }
  }
}

output "aca_gemma4_31b_it_a100_fqdn" {
  value = azurerm_container_app.aca_gemma4_31b_it_a100.ingress.0.fqdn
}
