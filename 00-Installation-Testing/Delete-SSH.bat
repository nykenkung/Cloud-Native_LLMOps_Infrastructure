set TARGET=WSL_SSH

ssh %TARGET% "rm -rf ~/00-Installation-Testing ~/01-Hardware-OS-Configuration ~/02-Kubernetes ~/03-Helm ~/04-AMD-ROCm-DXG ~/05-Ingress-Nginx ~/06-CloudNativePG ~/07-External-Secrets-Operator ~/08-Tailscale-Operator ~/09-Cloudflare-Tunnel ~/10-Grafana-Prometheus-Stack ~/11-JuiceFS-CSI-Driver ~/12-ArgoCD-GitOps ~/13-Falco-Security ~/14-Valkey-Cache ~/15-LLaMAcpp-ROCm ~/16-KEDA-Autoscaler ~/17-RAG-Retrieval-Reranker ~/18-LiteLLM-Gateway ~/19-Open-WebUI ~/20-SearXNG-Crawl4AI ~/21-CrispASR-Audio ~/22-ComfyUI ~/23-Hermes-Agent"
timeout /t 3