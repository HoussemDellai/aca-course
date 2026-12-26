# Deploying LLMs on Serverless GPU with Azure Container Apps

These examples deploy Qwen and Gemma models on an NVIDIA A100 using Azure Container Apps (ACA) serverless GPUs.

There are two independent **Qwen4-35B-A3B** examples. [`qwen4-vllm`](qwen4-vllm) deploys a new environment for the original BF16 checkpoint. [`qwen4`](qwen4/main.tf) adds a Q8_0 llama.cpp app to an existing A100 environment. Neither uses the parent lab's Terraform state.

![](images/architecture.png)

## Qwen4-35B-A3B on one A100: vLLM and BF16

The [official checkpoint](https://huggingface.co/Qwen/Qwen4-35B-A3B) is about **106 GiB**. To fit it on one 80 GiB A100 without quantizing the weights, vLLM keeps the 20B n-gram embedding table (about 41 GB) in pinned host RAM. It does not read embeddings from storage on every token.

- **Precision:** Qwen4 sparse attention in vLLM requires BF16, not FP16. The A100 (SM80) cannot use the [default recipe's](https://recipes.vllm.ai/Qwen/Qwen4-35B-A3B) NVFP4 KV cache and FP8 indexer. Both use BF16 here.
- **Memory limits:** One sequence, 8,192 tokens including the response, 1,024-token prefill chunks, eager execution, no speculative decoding, one inline image up to 524,288 pixels after resizing, and no video.
- **Reproducibility:** The vLLM image is pinned by digest. The model, tokenizer and custom code use the same pinned Hugging Face revision.

### Measured on ACA in Italy North

With vLLM 0.36.0 on a single NVIDIA A100 80GB PCIe, the model answered a question about the start of an **8,006-token prompt** correctly. These are observations from this deployment, not startup or memory guarantees.

| Stage | Observed result |
| --- | --- |
| First download | 8m 13s; the cache used 105.87 GiB of 128 GiB. ACA scaled down the first replica before readiness was confirmed. |
| Cached activation | 17m 20s from scale-up to the first observed HTTPS `/health` 200. Loading all 33 shards took 11m, then profiling and warm-up took 1m 56s. |
| Wake from zero | The `curl.exe` command below took 18m 23s and 16m 23s on two cached starts, including six and five timeouts respectively. |
| Live API tests | All seven tests passed in 23.3s immediately after the second wake. The replica was ready with zero restarts. |
| GPU memory | vLLM reported 66.27 GiB for model loading and room for 5.14 GiB of KV cache. After the long prompt, `nvidia-smi` showed 77,220 MiB used (75.41 GiB). |
| Host memory | The engine process used 42.81 GiB of resident RAM after inference, with a 51.17 GiB high-water mark. This is not total container memory. |
| Scale to zero | On three runs, ACA scaled down about 5–6 minutes after the last request. The environment reported zero A100s in use each time. |

### Deploy with Terraform

Use PowerShell from this lab directory, with Terraform 1.14+, Azure CLI (`az login` and the `containerapp` extension), and Python 3. Choose a subscription with `Microsoft.App`, `Microsoft.Network` and `Microsoft.Storage` registered. The example uses **Italy North** and a new resource group. The first plan creates only the group, network and environment so you can check serverless quota before paying for storage or compute.

```powershell
$env:ARM_SUBSCRIPTION_ID = '<subscription-id>'
$env:TF_VAR_location = 'italynorth'
$env:TF_VAR_resource_group_name = 'rg-aca-qwen4-vllm-it'
$env:TF_VAR_client_ipv4 = (Invoke-RestMethod 'https://api.ipify.org?format=json').ip
$states = Join-Path $env:LOCALAPPDATA "aca-course\qwen4-vllm\$env:ARM_SUBSCRIPTION_ID"
terraform -chdir=qwen4-vllm init "-backend-config=workspace_dir=$states"
terraform -chdir=qwen4-vllm workspace select -or-create $env:TF_VAR_location
terraform -chdir=qwen4-vllm validate
terraform -chdir=qwen4-vllm plan '-target=azurerm_container_app_environment.gpu' '-out=foundation.tfplan'
terraform -chdir=qwen4-vllm apply foundation.tfplan
az containerapp env list-usages --subscription $env:ARM_SUBSCRIPTION_ID `
  -g $env:TF_VAR_resource_group_name -n aca-env-qwen4-vllm `
  --query "value[?name.value=='ManagedEnvironmentConsumptionNCA100Gpus'].{Used:currentValue,Limit:limit}" -o table
```

Continue only if the environment is ready and **Used < Limit**. This is the **environment** quota, not the regional dedicated GPU limit. A supported region can still run out of capacity. If Azure reports `ManagedEnvironmentCapacityHeavyUsageError`, use a different supported region, a new resource group **and a separate workspace**. Changing the location in the same state can replace resources.

Review each saved plan before applying it. For updates, reuse the subscription, backend directory, workspace and variables above, skip the targeted plan, and use the full plan below. Keep state and plans private: they can contain credentials. Do not lose the state when changing machines or checkouts.

```powershell
terraform -chdir=qwen4-vllm plan -out=tfplan
terraform -chdir=qwen4-vllm apply tfplan
terraform -chdir=qwen4-vllm output -raw url
```

### Warm up and test the API

The app allows HTTPS from one public IPv4. Set `TF_VAR_client_ipv4` explicitly if your client uses another egress IP and reapply after network changes. vLLM also requires a bearer key for `/v1` (not `/health`).

**After deployment or scale-to-zero**, warm up the app before sending a completion. A single request can time out and ACA can scale down while vLLM is still loading. Retry only the idempotent health check during startup, then stop polling so an idle replica can scale to zero. Individual curl timeouts are expected. To check progress, use `az containerapp replica list @app -o table` and `az containerapp logs show @app --tail 30`.

For an existing deployment, sign in with Azure CLI and set `ARM_SUBSCRIPTION_ID` and `TF_VAR_resource_group_name` as above. You need permission to read the app and its secret, not access to Terraform state. Fetch the key **before** warm-up so a slow Azure CLI lookup cannot use up the idle window.

```powershell
$app = @('--subscription', $env:ARM_SUBSCRIPTION_ID, '-g', $env:TF_VAR_resource_group_name, '-n', 'qwen-4-35b-vllm-a100')
$fqdn = az containerapp show @app --query properties.configuration.ingress.fqdn -o tsv
if ($LASTEXITCODE -or !$fqdn) { throw 'Could not find the app endpoint.' }
$url = "https://$fqdn"
& {
  $key = az containerapp secret show @app --secret-name vllm-api-key --query value -o tsv
  if ($LASTEXITCODE -or !$key) { throw 'Could not read the vLLM key.' }
  curl.exe --fail --silent --show-error --max-time 150 --retry 180 --retry-delay 20 --retry-max-time 3600 "$url/health"
  if ($LASTEXITCODE) { throw 'Warm-up failed. Check the ingress IP and replica logs.' }
  $previousKey = $env:VLLM_API_KEY
  try {
    $env:VLLM_API_KEY = $key
    python test_qwen4.py $url --vllm
    if ($LASTEXITCODE) { throw 'Qwen4 tests failed.' }
  } finally {
    $env:VLLM_API_KEY = $previousKey
  }
}
```

The client checks authentication, health and model ID, arithmetic, long-prompt recall, streaming, vision and a tool round trip. It uses `tool_choice: "auto"` to exercise the Qwen4 parser. A forced named tool can return `finish_reason: "stop"` in vLLM even when a structured call is present.

For your own requests, use `$url/v1` as the OpenAI base URL and `Qwen/Qwen4-35B-A3B` as the model. Set `reasoning_effort` to `"none"` for short answers. The app scales from zero to one replica (8 vCPU, 112 GiB RAM, one A100). The configured idle cooldown is five minutes.

### Storage, cost and cleanup

The 128 GiB Premium LRS Azure Files share retains the download at zero replicas. Storage public access is disabled. A [Files private endpoint](https://learn.microsoft.com/azure/storage/files/storage-files-networking-endpoints) on a separate subnet and private DNS let ACA mount the normal `*.file.core.windows.net` hostname. A service endpoint alone won't work with public access disabled. [ACA NFS mounts](https://learn.microsoft.com/azure/container-apps/storage-mounts) require unencrypted NFS traffic; the exception is limited to NFS, with secure transfer still required for other protocols. Keep the lab VNet isolated: NFS access is network-based, not authenticated with the vLLM key.

Estimated Italy North list prices: **$5.07 per active hour** plus **$32.38/month even at zero** ($24.58 for the share, $7.30 for 730 private endpoint hours and $0.50 for private DNS). [Private Link](https://azure.microsoft.com/pricing/details/private-link/) also charges for data processed, about $0.01/GB in either direction, including reads on cached starts. DNS queries, requests and other charges are extra. To remove this dedicated lab and its model cache, review `terraform -chdir=qwen4-vllm plan -destroy '-out=cleanup.tfplan'` in the same workspace, then apply that plan only if all listed resources should be deleted.

## Qwen4-35B-A3B on A100: llama.cpp and Q8_0

Qwen4 has 35B main parameters plus a 20B n-gram embedding table. This configuration uses the official **llama.cpp CUDA 12 server**, pinned to b13043's image digest, and the [GGML Q8_0 checkpoint](https://huggingface.co/ggml-org/Qwen4-35B-A3B-GGUF). It exposes an OpenAI-compatible API with the model alias `Qwen/Qwen4-35B-A3B`.

**Why llama.cpp here?** This example uses a smaller, quantized checkpoint that passed live tests on the A100. The GGUF artifact is Q8_0; changing a dtype flag does not restore the original weights. Use the separate vLLM configuration above for the 16-bit model.

Prerequisites: an existing workload-profiles environment with a profile named `GPU-NC24-A100`, available A100 quota, and read/write **NfsAzureFile** storage already registered on that environment. The approximately 49 GB checkpoint exceeds normal ephemeral storage limits. The app caches it in `/models/qwen4` on the mounted share, independently of other model caches. The PLE table is kept resident with `--lazy-mode off` to avoid per-token NFS reads.

Run from this lab directory in PowerShell, setting the subscription and resource names explicitly:

```powershell
$env:ARM_SUBSCRIPTION_ID = "<subscription-id>"
$env:TF_VAR_resource_group_name = "<existing-resource-group>"
$env:TF_VAR_environment_name = "aca-env-gpu-llm"
$env:TF_VAR_cache_storage_name = "<existing-nfs-environment-storage-name>"

terraform -chdir=qwen4 init
terraform -chdir=qwen4 fmt -check
terraform -chdir=qwen4 validate
terraform -chdir=qwen4 plan -out=tfplan
terraform -chdir=qwen4 apply tfplan

$url = terraform -chdir=qwen4 output -raw aca_qwen_4_35b_a100_url
python test_qwen4.py $url
```

Keep the `qwen4` state separate from the parent lab state; the environment is a read-only data source, not a resource this configuration manages. Run the above commands from the same directory on subsequent updates, or configure your own remote state backend before sharing deployment ownership.

The app reserves **8 vCPU, 112 GiB host RAM, and one A100**, with two inference slots sharing a 32,768-token context budget (16,384 tokens per slot). Both CPU thread pools are capped at 8, and `min_p` is set to zero as recommended by the model card. It scales between zero and one replica with a 30-minute idle cooldown. The first startup downloads the model; subsequent replicas reuse the NFS cache. Startup probes allow approximately 41 minutes. An ingress request can time out before the initial load completes; wait for the revision to become ready before running the smoke tests. Incoming requests and monitoring can prevent scale-to-zero.

`test_qwen4.py` uses only Python's standard library and checks health/model discovery, a known-answer chat completion, SSE streaming, image understanding using an in-memory red PNG, and a structured function-call round trip. It fails on HTTP errors or incorrect output, including the server's diagnostic response. For short responses, set `chat_template_kwargs: {"enable_thinking": false, "reasoning_effort": "off"}`; specifying only `reasoning_effort: "off"` conflicts with llama.cpp's default `enable_thinking: true` and returns HTTP 500. MTP is not enabled in this conservative A100 configuration.

HTTPS is required, but the example has **no API authentication**. Restrict ingress or add authentication before exposing sensitive data or production workloads. Each active replica incurs A100, CPU and RAM charges; the existing NFS storage is billed separately. Provisioning success alone does not establish that the model is ready.

## Deploy the resources

Ze use Terrqfor; to deploy the resources, run the following commands:

```bash
terraform init
terraform plan
terraform apply -auto-approve
```

Both model apps (Gemma and Qwen) use `min_replicas = 0` and scale to zero when there is no HTTP traffic. The existing cooldown is 1800 seconds (30 minutes), and each app scales up to one replica when requests arrive. Requests after scaling to zero incur a cold start while the model loads.

The following resources will be deployed:

![](images/resources.png)

Both model apps use `min_replicas = 0` and `max_replicas = 1`, with HTTP-based scaling. They can scale to zero after the existing 1,800-second (30-minute) idle cooldown. Incoming HTTP traffic triggers scale-up; expect a cold-start delay while the model loads. Requests from clients or monitoring through the apps' ingress can keep them active.

Changing scaling settings creates new revisions. In single-revision mode, Azure keeps the old replicas running until replacements are ready. If both available A100 GPUs are already occupied, the rollout can stall with `WorkLoad Profile Full` or GPU quota errors. Completing the rollout requires spare GPU quota or an approved service interruption to deactivate the old revisions.

Open WebUI enables web search by default for chats using its built-in DDGS metasearch engine, which does not require an API key. Users can change their personal web search preference. DDGS relies on public search providers, which may rate-limit or block automated requests.

Open WebUI persists these settings in its configuration database. For an existing installation, saved settings can take precedence over the environment variables; update the web search engine and default interface settings in the admin panel if needed. See the [DDGS setup guide](https://docs.openwebui.com/features/chat-conversations/web-search/providers/ddgs/) and [configuration persistence guidance](https://docs.openwebui.com/reference/env-configuration/#important-note-on-configvar-environment-variables).

On Azure Container Apps you can use Serverless GPU to run your containerized applications on demand, without having to manage the underlying infrastructure. The available GPU types include `NVIDIA A100`, `NVIDIA T4`. The supported GPU types are avialble with the following command.

```bash
az containerapp env workload-profile list-supported --location swedencentral -o table
Location       Name
# -------------  -------------------------
# swedencentral  D4
# swedencentral  D8
# swedencentral  D16
# swedencentral  D32
# swedencentral  E4
# swedencentral  E8
# swedencentral  E16
# swedencentral  E32
# swedencentral  Consumption
# swedencentral  Flex
# swedencentral  Consumption-GPU-NC24-A100
# swedencentral  Consumption-GPU-NC8as-T4
```

## Dedicated profile details

| Classification | Profile names | vCPU range | Memory range | GPU type | Regions | Allocation |
| --- | --- | --- | --- | --- | --- | --- |
| General Purpose | **D4, D8, D16, D32** | 4–32 | 16–128 GiB | None | All supported regions | per node |
| Memory Optimized | **E4, E8, E16, E32** | 4–32 | 32–256 GiB | None | All supported regions | per node |
| Confidential Compute | **DC4, DC8, DC16, DC32, DC48, DC64, DC96** | 4-96 | 16-384 GiB | None | UAENorth | per node |
| GPU | **NC24-A100, NC48-A100, NC96-A100** | 24–96 | 220–880 GiB | A100 | West US 3, North Europe | per node |

## Flexible profile details (preview)

| Profile names | vCPU range | Memory range | Regions | Allocation |
| --- | --- | --- | --- | --- |
| **Flexible** | 0.25-4 | 0.5-16 GiB | Australia East, Brazil South, Canada Central, Canada East, Central India, East Asia, Germany West Central, Korea Central, North Europe, Southeast Asia, Sweden Central, UK West, West Central US, West US 3 | per replica |

## Running Gemma4 31B on Serverless GPU

Gemma4 31B is a large language model that requires a GPU to run efficiently. In this example, we deployed Gemma4 31B on an NVIDIA A100 GPU using Azure Container Apps. It's endpoint is available from terraform output

## Testing Gemma4 31B on Serverless GPU

For testing the model, we use Python Notebook. The notebook is available in the `testing_llm_on_aca_gpu.ipynb` file. The notebook demonstrates how to send requests to the Gemma4 31B model and receive responses.

Just open it in VSCode and run the cells. The notebook will use the endpoint of the Gemma4 31B model deployed on Azure Container Apps.

## Cost of GPU serverless profiles

### NC T4 v3 Monthly Cost Breakdown

| Resource                | Calculation                       | Monthly Cost ($) |
| ----------------------- | --------------------------------- | ---------------- |
| NC T4 v3 (GPU)          | 0.000095 × 60 × 60 × 24 × 30      | 246.24           |
| NC T4 v3 (vCPU ×8)      | 0.000024 × 60 × 60 × 24 × 30 × 8  | 497.664          |
| NC T4 v3 (Memory ×56GB) | 0.000003 × 60 × 60 × 24 × 30 × 56 | 435.456          |
| **TOTAL**               | 246.24 + 497.664 + 435.456        | **1,179.36**     |

### NC A100 v4 Monthly Cost Breakdown

| Resource                   | Calculation                        | Monthly Cost ($) |
| -------------------------- | ---------------------------------- | ---------------- |
| NC A100 v4 (GPU)           | 0.000688 × 60 × 60 × 24 × 30       | 1,783.296        |
| NC A100 v4 (vCPU ×24)      | 0.000024 × 60 × 60 × 24 × 30 × 24  | 1,492.992        |
| NC A100 v4 (Memory ×220GB) | 0.000003 × 60 × 60 × 24 × 30 × 220 | 1,710.72         |
| **TOTAL**                  | 1,783.296 + 1,492.992 + 1,710.72   | **4,987.008**    |

*The GPU prices shown above are in addition to the active usage vCPU and RAM prices for your Container App

Azure VM and AKS (NC24ads_A100_v4) : **$3,438 / month**

Gemma4 is using 2 vCPU and 16GB Memory (you don’t pay for unallocated vCPU and Memory)

1,783 + (0.000024 × 60 × 60 × 24 × 30 × 2) + (0.000003 × 60 × 60 × 24 × 30 × 16) = **$2,032 / month**

## Important notes

* In Serverless GPU profiles, the GPU cost is in addition to the active usage vCPU and RAM prices for your Container App.
You pay for the entire GPU cost, even if your Container App only uses a fraction of the GPU's resources.
But, for CPU and Memory, you only pay for the resources your Container App actually reserves.
To reduce cost, it is very important to right-size the vCPU and Memory for your Container App when using Serverless GPU profiles. You can use Azure Monitor to track the actual resource usage of your Container App and adjust the vCPU and Memory accordingly.
