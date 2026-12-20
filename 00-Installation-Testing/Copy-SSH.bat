@echo off
chcp 65001 >nul
set "TARGET=WSL_SSH"
set "TEMP_LIST=%TEMP%\TEMP_LIST.txt"

pushd "%~dp0.."

for /f "delims=:" %%N in ('findstr /n "^:FILES$" "%~f0"') do set "F_START=%%N"

type nul > "%TEMP_LIST%"
for /f "usebackq skip=%F_START% delims=" %%A in ("%~f0") do (
    if exist "%%~A" (
        >>"%TEMP_LIST%" echo %%~A
    ) else (
        echo Not found: %%~A
    )
)

echo Syncing files to %TARGET%...
tar -cf - -T "%TEMP_LIST%" | ssh %TARGET% "tar -xvf - -C ~/ && sed -i 's/\r$//' ~/00-Installation-Testing/*.sh ~/03-Helm/init-helm-repos.sh && chmod +x ~/00-Installation-Testing/*.sh ~/03-Helm/init-helm-repos.sh"

del /q "%TEMP_LIST%" 2>nul
popd
timeout /t 3

:FILES
00-Installation-Testing\Menu.sh
00-Installation-Testing\01-Hardware-OS-Configuration.sh
00-Installation-Testing\02-Kubernetes.sh
00-Installation-Testing\03-Helm.sh
00-Installation-Testing\04-AMD-ROCm-DXG.sh
00-Installation-Testing\05-Ingress-Nginx.sh
00-Installation-Testing\06-CloudNativePG.sh
00-Installation-Testing\07-External-Secrets-Operator.sh
00-Installation-Testing\08-Tailscale-Operator.sh
00-Installation-Testing\09-Cloudflare-Tunnel.sh
00-Installation-Testing\10-Grafana-Prometheus-Stack.sh
00-Installation-Testing\11-JuiceFS-CSI-Driver.sh
00-Installation-Testing\12-ArgoCD-GitOps.sh
00-Installation-Testing\13-Falco-Security.sh
00-Installation-Testing\14-Valkey-Cache.sh
00-Installation-Testing\15-LLaMAcpp-ROCm.sh
00-Installation-Testing\16-KEDA-Autoscaler.sh
00-Installation-Testing\17-RAG-Retrieval-Reranker.sh
00-Installation-Testing\18-LiteLLM-Gateway.sh
00-Installation-Testing\19-Open-WebUI.sh
00-Installation-Testing\20-SearXNG-Crawl4AI.sh
00-Installation-Testing\21-CrispASR-Audio.sh
00-Installation-Testing\22-ComfyUI.sh
00-Installation-Testing\23-Hermes-Agent.sh
00-Installation-Testing\90-Cluster-Maintenance.sh
00-Installation-Testing\91-Check-Resource-Capacity.sh
00-Installation-Testing\92-PostgreSQL-Valkey-CLI.sh
00-Installation-Testing\93-Open-WebUI-Backup-Recovery.sh
00-Installation-Testing\94-Download-LLM.sh
00-Installation-Testing\95-Implement-LLM.sh
00-Installation-Testing\96-LLM-Stream-Chat.sh
00-Installation-Testing\97-Audio-TTS-STT.sh
00-Installation-Testing\98-Enable-LLM-On-Off.sh
00-Installation-Testing\99-Export-ESO-Secrets.sh
00-Installation-Testing\100-Test-LLM-Benchmark.sh
00-Installation-Testing\101-Test-AI-Stack-E2E.sh
00-Installation-Testing\102-Test-Cluster-Security-Penetration.sh
00-Installation-Testing\103-Test-RAG-Benchmark.sh
00-Installation-Testing\104-Test-Concurrency-Throughput.sh
00-Installation-Testing\105-Test-LongContext-NIAH-VRAM.sh
00-Installation-Testing\106-Test-LLM-Guardrails-OWASP.sh
00-Installation-Testing\107-Test-Storage-Persistence-Failover.sh
00-Installation-Testing\108-Test-Firewall-Network-Boundary.sh
00-Installation-Testing\109-Test-Supply-Chain-Security.sh
00-Installation-Testing\110-Test-AI-Gateway-Resilience.sh

01-Hardware-OS-Configuration\wsl_example.conf

02-Kubernetes\config.yaml

03-Helm\init-helm-repos.sh

04-AMD-ROCm-DXG\1-AMD-ROCDXG-Namespace.yaml
04-AMD-ROCm-DXG\2-AMD-ROCDXG-Deployment.yaml

05-Ingress-Nginx\1-Ingress-Nginx-Namespace.yaml
05-Ingress-Nginx\2-Ingress-Nginx-Security-Headers.yaml

06-CloudNativePG\1-CloudNativePG-Namespace.yaml
06-CloudNativePG\2-CloudNativePG-Operator.yaml

07-External-Secrets-Operator\1-External-Secrets-Namespace.yaml
07-External-Secrets-Operator\My-Google-Cloud-Platform-CSS.yaml
07-External-Secrets-Operator\wif-credentials.json

08-Tailscale-Operator\1-Tailscale-Namespace.yaml
08-Tailscale-Operator\2-Tailscale-ProxyGroup.yaml
08-Tailscale-Operator\My-Tailscale-ExternalSecret.yaml

09-Cloudflare-Tunnel\1-Cloudflare-KV-Namespace.yaml
09-Cloudflare-Tunnel\2-Cloudflare-KV-ServiceAccount.yaml
09-Cloudflare-Tunnel\3-Cloudflare-KV-RBAC.yaml
09-Cloudflare-Tunnel\4-Cloudflare-KV-RoleBinding.yaml
09-Cloudflare-Tunnel\5-Cloudflare-ES-RBAC.yaml
09-Cloudflare-Tunnel\6-Cloudflare-ES-RoleBinding.yaml
09-Cloudflare-Tunnel\7-Cloudflare-KV-CronJob.yaml
09-Cloudflare-Tunnel\8-Cloudflare-Tunnel-Deployment.yaml
09-Cloudflare-Tunnel\My-Cloudflare-KV-ExternalSecret.yaml
09-Cloudflare-Tunnel\My-Cloudflare-Tunnel-ExternalSecret.yaml

10-Grafana-Prometheus-Stack\1-Grafana-Namespace.yaml
10-Grafana-Prometheus-Stack\2-Grafana-Ingress.yaml
10-Grafana-Prometheus-Stack\3-Grafana-AI-Stack-Infra.yaml
10-Grafana-Prometheus-Stack\4-Grafana-Database-Cache.yaml
10-Grafana-Prometheus-Stack\5-Grafana-LLM-Inference.yaml
10-Grafana-Prometheus-Stack\6-Grafana-ComfyUI-GPU-Reverse-Proxy.yaml
10-Grafana-Prometheus-Stack\My-Grafana-Config.yaml
10-Grafana-Prometheus-Stack\My-Grafana-ExternalSecret.yaml

11-JuiceFS-CSI-Driver\1-Cloudflare-JuiceFS-Postgres.yaml
11-JuiceFS-CSI-Driver\2-Cloudflare-JuiceFS-StorageClass.yaml
11-JuiceFS-CSI-Driver\3-Cloudflare-JuiceFS-Postgres-PodMonitor.yaml
11-JuiceFS-CSI-Driver\My-Cloudflare-JuiceFS-ExternalSecret.yaml

12-ArgoCD-GitOps\1-ArgoCD-Namespace.yaml
12-ArgoCD-GitOps\2-ArgoCD-Install.yaml
12-ArgoCD-GitOps\3-ArgoCD-Ingress.yaml
12-ArgoCD-GitOps\My-ArgoCD-ExternalSecret.yaml

13-Falco-Security\1-Falco-Namespace.yaml
13-Falco-Security\2-Falco-Ingress.yaml
13-Falco-Security\My-Falco-Config.yaml
13-Falco-Security\My-Falco-ExternalSecret.yaml

14-Valkey-Cache\1-Valkey-Namespace.yaml
14-Valkey-Cache\2-Valkey-Deployment.yaml
14-Valkey-Cache\3-Valkey-Service.yaml
14-Valkey-Cache\4-Valkey-NetworkPolicy.yaml
14-Valkey-Cache\5-Valkey-PodMonitor.yaml

15-LLaMAcpp-ROCm\1-LLaMAcpp-Namespace.yaml
15-LLaMAcpp-ROCm\2-LLaMAcpp-PersistentVolumeClaim.yaml
15-LLaMAcpp-ROCm\3-LLaMAcpp-Deployment.yaml
15-LLaMAcpp-ROCm\4-LLaMAcpp-Service.yaml
15-LLaMAcpp-ROCm\5-LLaMAcpp-NetworkPolicy.yaml
15-LLaMAcpp-ROCm\6-LLaMAcpp-ServiceMonitor.yaml
15-LLaMAcpp-ROCm\My-LLaMAcpp-Config.yaml
15-LLaMAcpp-ROCm\My-LLaMAcpp-ExternalSecret.yaml

16-KEDA-Autoscaler\1-LLaMAcpp-KEDA-ScaledObject.yaml

17-RAG-Retrieval-Reranker\1-LLaMAcpp-Reranker-Namespace.yaml
17-RAG-Retrieval-Reranker\2-LLaMAcpp-Reranker-Deployment.yaml
17-RAG-Retrieval-Reranker\3-LLaMAcpp-Reranker-Service.yaml
17-RAG-Retrieval-Reranker\4-LLaMAcpp-Reranker-NetworkPolicy.yaml
17-RAG-Retrieval-Reranker\5-LLaMAcpp-Reranker-ServiceMonitor.yaml
17-RAG-Retrieval-Reranker\My-LLaMAcpp-Reranker-Config.yaml

18-LiteLLM-Gateway\1-LiteLLM-Namespace.yaml
18-LiteLLM-Gateway\2-LiteLLM-Postgres-Cluster.yaml
18-LiteLLM-Gateway\3-LiteLLM-Deployment.yaml
18-LiteLLM-Gateway\4-LiteLLM-Service.yaml
18-LiteLLM-Gateway\5-LiteLLM-NetworkPolicy.yaml
18-LiteLLM-Gateway\6-LiteLLM-Postgres-NetworkPolicy.yaml
18-LiteLLM-Gateway\7-LiteLLM-ServiceMonitor.yaml
18-LiteLLM-Gateway\8-LiteLLM-Postgres-PodMonitor.yaml
18-LiteLLM-Gateway\9-LiteLLM-Ingress.yaml
18-LiteLLM-Gateway\My-LiteLLM-Config.yaml
18-LiteLLM-Gateway\My-LiteLLM-CrispASR-ExternalSecret.yaml
18-LiteLLM-Gateway\My-LiteLLM-Postgres-ExternalSecret.yaml

19-Open-WebUI\1-Open-WebUI-Namespace.yaml
19-Open-WebUI\2-Open-WebUI-Postgres-Cluster.yaml
19-Open-WebUI\3-Open-WebUI-Deployment.yaml
19-Open-WebUI\4-Open-WebUI-Service.yaml
19-Open-WebUI\5-Open-WebUI-NetworkPolicy.yaml
19-Open-WebUI\6-Open-WebUI-Postgres-NetworkPolicy.yaml
19-Open-WebUI\7-Open-WebUI-Postgres-PodMonitor.yaml
19-Open-WebUI\8-Open-WebUI-Ingress.yaml
19-Open-WebUI\My-Open-WebUI-Config.yaml
19-Open-WebUI\My-Open-WebUI-ExternalSecret.yaml
19-Open-WebUI\My-Open-WebUI-Postgres-ExternalSecret.yaml

20-SearXNG-Crawl4AI\1-SearXNG-Namespace.yaml
20-SearXNG-Crawl4AI\2-SearXNG-Crawl4AI-Deployment.yaml
20-SearXNG-Crawl4AI\3-SearXNG-Service.yaml
20-SearXNG-Crawl4AI\4-Crawl4AI-Service.yaml
20-SearXNG-Crawl4AI\5-SearXNG-NetworkPolicy.yaml
20-SearXNG-Crawl4AI\6-SearXNG-Ingress.yaml
20-SearXNG-Crawl4AI\My-SearXNG-Config.yaml
20-SearXNG-Crawl4AI\My-SearXNG-ExternalSecret.yaml

21-CrispASR-Audio\1-CrispASR-Namespace.yaml
21-CrispASR-Audio\2-CrispASR-Deployment.yaml
21-CrispASR-Audio\3-CrispASR-Service.yaml
21-CrispASR-Audio\4-CrispASR-NetworkPolicy.yaml
21-CrispASR-Audio\5-CrispASR-Ingress.yaml
21-CrispASR-Audio\My-CrispASR-ExternalSecret.yaml
21-CrispASR-Audio\My-CrispASR-Kokoro-ONNX-Config.yaml
21-CrispASR-Audio\My-CrispASR-Kokoro-ONNX-Rules.yaml
21-CrispASR-Audio\My-CrispASR-Kokoro-ONNX-WebUI.yaml

22-ComfyUI\1-ComfyUI-Namespace.yaml
22-ComfyUI\2-ComfyUI-Postgres-Cluster.yaml
22-ComfyUI\3-ComfyUI-Service.yaml
22-ComfyUI\4-ComfyUI-Deployment.yaml
22-ComfyUI\5-ComfyUI-NetworkPolicy.yaml
22-ComfyUI\6-ComfyUI-Postgres-NetworkPolicy.yaml
22-ComfyUI\7-ComfyUI-Postgres-PodMonitor.yaml
22-ComfyUI\8-ComfyUI-Ingress.yaml
22-ComfyUI\9-ComfyUI-GPU-Reverse-Proxy-RBAC.yaml
22-ComfyUI\10-ComfyUI-GPU-Reverse-Proxy-PodMonitor.yaml
22-ComfyUI\My-ComfyUI-Config.yaml
22-ComfyUI\My-ComfyUI-ExternalSecret.yaml
22-ComfyUI\My-ComfyUI-GPU-Reverse-Proxy-Config.yaml
22-ComfyUI\My-ComfyUI-Postgres-ExternalSecret.yaml

23-Hermes-Agent\1-Hermes-Namespace.yaml
23-Hermes-Agent\2-Hermes-Deployment.yaml
23-Hermes-Agent\3-Hermes-Service.yaml
23-Hermes-Agent\4-Hermes-NetworkPolicy.yaml
23-Hermes-Agent\5-Hermes-Ingress.yaml
23-Hermes-Agent\My-Hermes-Config.yaml
23-Hermes-Agent\My-Hermes-ExternalSecret.yaml