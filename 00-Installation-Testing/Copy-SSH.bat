set TARGET=WSL_SSH

pushd "%~dp0.."

ssh %TARGET% "mkdir -p ~/00-Installation-Testing ~/01-Hardware-OS-Configuration ~/02-AMD-ROCm-DXG ~/03-Kubernetes ~/04-Helm ~/05-External-Secrets-Operator ~/06-Tailscale-Operator ~/07-Cloudflare-Tunnel ~/08-Ingress-Nginx ~/09-JuiceFS-CSI-Driver ~/10-CloudNativePG ~/11-Valkey-Cache ~/12-ArgoCD-GitOps ~/13-Falco-Security ~/14-Grafana-Prometheus-Stack ~/15-KEDA-Autoscaler ~/16-LLaMAcpp-ROCm ~/17-RAG-Retrieval-Reranker ~/18-LiteLLM-Gateway ~/19-Open-WebUI ~/20-SearXNG-Crawl4AI ~/21-CrispASR-Audio ~/K8s-OIDC-Provider/.well-known"

scp ^
 "00-Installation-Testing\Menu.sh" ^
 "00-Installation-Testing\01-Hardware-OS-Configuration.sh" ^
 "00-Installation-Testing\02-AMD-ROCm-DXG.sh" ^
 "00-Installation-Testing\03-Kubernetes.sh" ^
 "00-Installation-Testing\04-Helm.sh" ^
 "00-Installation-Testing\05-External-Secrets-Operator.sh" ^
 "00-Installation-Testing\06-Tailscale-Operator.sh" ^
 "00-Installation-Testing\07-Cloudflare-Tunnel.sh" ^
 "00-Installation-Testing\08-Ingress-Nginx.sh" ^
 "00-Installation-Testing\09-JuiceFS-CSI-Driver.sh" ^
 "00-Installation-Testing\10-CloudNativePG.sh" ^
 "00-Installation-Testing\11-Valkey-Cache.sh" ^
 "00-Installation-Testing\12-ArgoCD-GitOps.sh" ^
 "00-Installation-Testing\13-Falco-Security.sh" ^
 "00-Installation-Testing\14-Grafana-Prometheus-Stack.sh" ^
 "00-Installation-Testing\15-KEDA-Autoscaler.sh" ^
 "00-Installation-Testing\16-LLaMAcpp-ROCm.sh" ^
 "00-Installation-Testing\17-RAG-Retrieval-Reranker.sh" ^
 "00-Installation-Testing\18-LiteLLM-Gateway.sh" ^
 "00-Installation-Testing\19-Open-WebUI.sh" ^
 "00-Installation-Testing\20-SearXNG-Crawl4AI.sh" ^
 "00-Installation-Testing\21-CrispASR-Audio.sh" ^
 "00-Installation-Testing\90-Cluster-Maintenance.sh" ^
 "00-Installation-Testing\91-Check-Resource-Capacity.sh" ^
 "00-Installation-Testing\92-PostgreSQL-Valkey-CLI.sh" ^
 "00-Installation-Testing\93-Open-WebUI-Backup-Recovery.sh" ^
 "00-Installation-Testing\94-Download-LLM.sh" ^
 "00-Installation-Testing\95-Implement-LLM.sh" ^
 "00-Installation-Testing\96-LLM-Stream-Chat.sh" ^
 "00-Installation-Testing\97-Audio-TTS-STT.sh" ^
 "00-Installation-Testing\99-Export-ESO-Secrets.sh" ^
 "00-Installation-Testing\100-Test-LLM-Benchmark.sh" ^
 "00-Installation-Testing\101-Test-AI-Stack-E2E.sh" ^
 "00-Installation-Testing\102-Test-Cluster-Security-Penetration.sh" ^
 "00-Installation-Testing\103-Test-RAG-Benchmark.sh" ^
 "00-Installation-Testing\104-Test-Concurrency-Throughput.sh" ^
 "00-Installation-Testing\105-Test-LongContext-NIAH-VRAM.sh" ^
 "00-Installation-Testing\106-Test-LLM-Guardrails-OWASP.sh" ^
 "00-Installation-Testing\107-Test-Storage-Persistence-Failover.sh" ^
 "00-Installation-Testing\108-Test-Firewall-Network-Boundary.sh" ^
 "00-Installation-Testing\109-Test-Supply-Chain-Security.sh" ^
 "00-Installation-Testing\110-Test-AI-Gateway-Resilience.sh" ^
 %TARGET%:~/00-Installation-Testing/

scp ^
 "01-Hardware-OS-Configuration\wsl.conf" %TARGET%:~/01-Hardware-OS-Configuration/

scp ^
 "02-AMD-ROCm-DXG\1-AMD-ROCDXG-Namespace.yaml" ^
 "02-AMD-ROCm-DXG\2-AMD-ROCDXG-Deployment.yaml" ^
 %TARGET%:~/02-AMD-ROCm-DXG/

scp "03-Kubernetes\config.yaml" %TARGET%:~/03-Kubernetes/

scp "04-Helm\init-helm-repos.sh" %TARGET%:~/04-Helm/

scp ^
 "05-External-Secrets-Operator\1-External-Secrets-Namespace.yaml" ^
 "05-External-Secrets-Operator\Google-Cloud-Platform-CSS.yaml" ^
 "05-External-Secrets-Operator\wif-credentials.json" ^
 %TARGET%:~/05-External-Secrets-Operator/

scp ^
 "06-Tailscale-Operator\1-Tailscale-Namespace.yaml" ^
 "06-Tailscale-Operator\2-Tailscale-ProxyGroup.yaml" ^
 "06-Tailscale-Operator\My-Tailscale-ExternalSecret.yaml" ^
 %TARGET%:~/06-Tailscale-Operator/

scp ^
 "07-Cloudflare-Tunnel\1-Cloudflare-KV-Namespace.yaml" ^
 "07-Cloudflare-Tunnel\2-Cloudflare-KV-ServiceAccount.yaml" ^
 "07-Cloudflare-Tunnel\3-Cloudflare-KV-RBAC.yaml" ^
 "07-Cloudflare-Tunnel\4-Cloudflare-KV-RoleBinding.yaml" ^
 "07-Cloudflare-Tunnel\5-Cloudflare-ES-RBAC.yaml" ^
 "07-Cloudflare-Tunnel\6-Cloudflare-ES-RoleBinding.yaml" ^
 "07-Cloudflare-Tunnel\7-Cloudflare-KV-CronJob.yaml" ^
 "07-Cloudflare-Tunnel\8-Cloudflare-Tunnel-Deployment.yaml" ^
 "07-Cloudflare-Tunnel\My-Cloudflare-KV-ExternalSecret.yaml" ^
 "07-Cloudflare-Tunnel\My-Cloudflare-Tunnel-ExternalSecret.yaml" ^
 %TARGET%:~/07-Cloudflare-Tunnel/

scp "08-Ingress-Nginx\1-Ingress-Nginx-Namespace.yaml" %TARGET%:~/08-Ingress-Nginx/

scp ^
 "09-JuiceFS-CSI-Driver\1-Cloudflare-JuiceFS-StorageClass.yaml" ^
 "09-JuiceFS-CSI-Driver\2-Cloudflare-JuiceFS-Postgres.yaml" ^
 "09-JuiceFS-CSI-Driver\My-Cloudflare-JuiceFS-ExternalSecret.yaml" ^
 %TARGET%:~/09-JuiceFS-CSI-Driver/

scp ^
 "10-CloudNativePG\1-CloudNativePG-Namespace.yaml" ^
 "10-CloudNativePG\2-CloudNativePG-Operator.yaml" ^
 %TARGET%:~/10-CloudNativePG/

scp ^
 "11-Valkey-Cache\1-LiteLLM-Valkey-Namespace.yaml" ^
 "11-Valkey-Cache\2-Valkey-Service.yaml" ^
 "11-Valkey-Cache\3-Valkey-NetworkPolicy.yaml" ^
 "11-Valkey-Cache\4-Valkey-Deployment.yaml" ^
 %TARGET%:~/11-Valkey-Cache/

scp ^
 "12-ArgoCD-GitOps\1-ArgoCD-Namespace.yaml" ^
 "12-ArgoCD-GitOps\2-ArgoCD-Ingress.yaml" ^
 "12-ArgoCD-GitOps\3-ArgoCD-Install.yaml" ^
 "12-ArgoCD-GitOps\My-ArgoCD-ExternalSecret.yaml" ^
 %TARGET%:~/12-ArgoCD-GitOps/

scp ^
 "13-Falco-Security\1-Falco-Namespace.yaml" ^
 "13-Falco-Security\2-Falco-Ingress.yaml" ^
 "13-Falco-Security\My-Falco-Config.yaml" ^
 "13-Falco-Security\My-Falco-ExternalSecret.yaml" ^
 %TARGET%:~/13-Falco-Security/

scp ^
 "14-Grafana-Prometheus-Stack\1-Grafana-Namespace.yaml" ^
 "14-Grafana-Prometheus-Stack\2-Grafana-Ingress.yaml" ^
 "14-Grafana-Prometheus-Stack\3-Grafana-LLaMAcpp-ROCm.yaml" ^
 "14-Grafana-Prometheus-Stack\My-Grafana-Config.yaml" ^
 "14-Grafana-Prometheus-Stack\My-Grafana-ExternalSecret.yaml" ^
 %TARGET%:~/14-Grafana-Prometheus-Stack/

scp "15-KEDA-Autoscaler\1-LLaMAcpp-KEDA-ScaledObject.yaml" %TARGET%:~/15-KEDA-Autoscaler/

scp ^
 "16-LLaMAcpp-ROCm\1-LLaMAcpp-Namespace.yaml" ^
 "16-LLaMAcpp-ROCm\2-LLaMAcpp-PersistentVolumeClaim.yaml" ^
 "16-LLaMAcpp-ROCm\3-LLaMAcpp-Deployment.yaml" ^
 "16-LLaMAcpp-ROCm\4-LLaMAcpp-Service.yaml" ^
 "16-LLaMAcpp-ROCm\5-LLaMAcpp-ServiceMonitor.yaml" ^
 "16-LLaMAcpp-ROCm\6-LLaMAcpp-NetworkPolicy.yaml" ^
 "16-LLaMAcpp-ROCm\My-LLaMAcpp-Config.yaml" ^
 "16-LLaMAcpp-ROCm\My-LLaMAcpp-ExternalSecret.yaml" ^
 %TARGET%:~/16-LLaMAcpp-ROCm/

scp ^
 "17-RAG-Retrieval-Reranker\1-LLaMAcpp-Reranker-Namespace.yaml" ^
 "17-RAG-Retrieval-Reranker\2-LLaMAcpp-Reranker-Deployment.yaml" ^
 "17-RAG-Retrieval-Reranker\3-LLaMAcpp-Reranker-Service.yaml" ^
 "17-RAG-Retrieval-Reranker\4-LLaMAcpp-Reranker-ServiceMonitor.yaml" ^
 "17-RAG-Retrieval-Reranker\5-LLaMAcpp-Reranker-NetworkPolicy.yaml" ^
 "17-RAG-Retrieval-Reranker\My-LLaMAcpp-Reranker-Config.yaml" ^
 %TARGET%:~/17-RAG-Retrieval-Reranker/

scp ^
 "18-LiteLLM-Gateway\1-LiteLLM-Namespace.yaml" ^
 "18-LiteLLM-Gateway\2-LiteLLM-Postgres-Cluster.yaml" ^
 "18-LiteLLM-Gateway\3-LiteLLM-Deployment.yaml" ^
 "18-LiteLLM-Gateway\4-LiteLLM-Service.yaml" ^
 "18-LiteLLM-Gateway\5-LiteLLM-ServiceMonitor.yaml" ^
 "18-LiteLLM-Gateway\6-LiteLLM-NetworkPolicy.yaml" ^
 "18-LiteLLM-Gateway\7-LiteLLM-Postgres-NetworkPolicy.yaml" ^
 "18-LiteLLM-Gateway\8-LiteLLM-Ingress.yaml" ^
 "18-LiteLLM-Gateway\My-LiteLLM-Config.yaml" ^
 "18-LiteLLM-Gateway\My-LiteLLM-CrispASR-ExternalSecret.yaml" ^
 "18-LiteLLM-Gateway\My-LiteLLM-Postgres-ExternalSecret.yaml" ^
 %TARGET%:~/18-LiteLLM-Gateway/

scp ^
 "19-Open-WebUI\1-Open-WebUI-Namespace.yaml" ^
 "19-Open-WebUI\2-Open-WebUI-Postgres-Cluster.yaml" ^
 "19-Open-WebUI\3-Open-WebUI-Deployment.yaml" ^
 "19-Open-WebUI\4-Open-WebUI-Service.yaml" ^
 "19-Open-WebUI\5-Open-WebUI-NetworkPolicy.yaml" ^
 "19-Open-WebUI\6-Open-WebUI-Postgres-NetworkPolicy.yaml" ^
 "19-Open-WebUI\7-Open-WebUI-Ingress.yaml" ^
 "19-Open-WebUI\My-Open-WebUI-Config.yaml" ^
 "19-Open-WebUI\My-Open-WebUI-ExternalSecret.yaml" ^
 "19-Open-WebUI\My-Open-WebUI-Postgres-ExternalSecret.yaml" ^
 %TARGET%:~/19-Open-WebUI/

scp ^
 "20-SearXNG-Crawl4AI\1-SearXNG-Namespace.yaml" ^
 "20-SearXNG-Crawl4AI\2-SearXNG-ConfigMap.yaml" ^
 "20-SearXNG-Crawl4AI\3-SearXNG-Service.yaml" ^
 "20-SearXNG-Crawl4AI\4-Crawl4AI-Service.yaml" ^
 "20-SearXNG-Crawl4AI\5-SearXNG-Crawl4AI-Deployment.yaml" ^
 "20-SearXNG-Crawl4AI\6-SearXNG-NetworkPolicy.yaml" ^
 "20-SearXNG-Crawl4AI\7-SearXNG-Ingress.yaml" ^
 %TARGET%:~/20-SearXNG-Crawl4AI/

scp ^
 "21-CrispASR-Audio\1-CrispASR-Namespace.yaml" ^
 "21-CrispASR-Audio\2-CrispASR-Service.yaml" ^
 "21-CrispASR-Audio\3-CrispASR-Kokoro-ONNX-Deployment.yaml" ^
 "21-CrispASR-Audio\4-CrispASR-NetworkPolicy.yaml" ^
 "21-CrispASR-Audio\5-CrispASR-Ingress.yaml" ^
 "21-CrispASR-Audio\My-CrispASR-ExternalSecret.yaml" ^
 "21-CrispASR-Audio\My-CrispASR-Kokoro-ONNX-Config.yaml" ^
 "21-CrispASR-Audio\My-CrispASR-Kokoro-ONNX-Rules.yaml" ^
 "21-CrispASR-Audio\My-CrispASR-Kokoro-ONNX-WebUI.yaml" ^
 %TARGET%:~/21-CrispASR-Audio/

scp "K8s-OIDC-Provider\jwks.json" %TARGET%:~/K8s-OIDC-Provider/
scp "K8s-OIDC-Provider\.well-known\openid-configuration" %TARGET%:~/K8s-OIDC-Provider/.well-known/

ssh %TARGET% "sed -i 's/\r$//' ~/00-Installation-Testing/*.sh ~/04-Helm/init-helm-repos.sh && chmod +x ~/00-Installation-Testing/*.sh ~/04-Helm/init-helm-repos.sh"

popd
pause