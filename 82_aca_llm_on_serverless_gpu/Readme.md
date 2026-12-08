# Deploying LLMs on Serverless GPU with Azure Container Apps

This project demonstrates how to deploy large language models (LLMs) on Azure Container Apps using serverless GPU capabilities. The example focuses on deploying the `Qwen-36B` model and `Gemma 4 31B` powerful LLMs, on an `NVIDIA A100` GPU.

The independent [`qwen4`](qwen4/main.tf) Terraform configuration adds **Qwen4-35B-A3B** to an existing A100 environment without changing the other apps or their Terraform state.

![](images/architecture.png)

## Qwen4-35B-A3B on A100

Qwen4 has 35B main parameters plus a 20B n-gram embedding table. This configuration uses the official **llama.cpp CUDA 12 server**, pinned to b13043's image digest, and the [GGML Q8_0 checkpoint](https://huggingface.co/ggml-org/Qwen4-35B-A3B-GGUF). It exposes an OpenAI-compatible API with the model alias `Qwen/Qwen4-35B-A3B`.

**Why not vLLM?** vLLM supports Qwen4, but its [documented Qwen4 configurations](https://recipes.vllm.ai/Qwen/Qwen4-35B-A3B) target newer GPUs and do not list A100; sparse-attention kernel compatibility was the concern. llama.cpp passed live tests on this A100. A vLLM deployment was not attempted, so this does not establish that every alternative vLLM configuration would fail.

**16-bit weights ("Q16"):** the usual formats are FP16/BF16, not a standard Q16 quantization. Both engines support 16-bit weights generally, and Qwen4 has an official BF16 checkpoint. The vLLM recipe lists approximately 72.7 GB of GPU-resident BF16 weights plus 41 GB of host-resident embeddings, before runtime/cache overhead, making one A100 80 GB tight and requiring validation. This deployment uses Q8_0; the selected GGUF repository does not currently offer a full F16/BF16 checkpoint. Switching requires different model artifacts or conversion, not just a configuration flag.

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
