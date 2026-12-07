set TARGET=WSL_SSH

ssh %TARGET% "rm -rf ~/00-Installation-Testing ~/01-Hardware-OS-Configuration ~/02-AMD-ROCm-DXG ~/03-Kubernetes ~/04-Helm ~/05-External-Secrets-Operator ~/06-Tailscale-Operator ~/07-Cloudflare-Tunnel ~/08-Ingress-Nginx ~/09-JuiceFS-CSI-Driver ~/10-CloudNativePG ~/11-Valkey-Cache ~/12-ArgoCD-GitOps ~/13-Falco-Security ~/14-Grafana-Prometheus-Stack ~/15-KEDA-Autoscaler ~/16-LLaMAcpp-ROCm ~/17-RAG-Retrieval-Reranker ~/18-LiteLLM-Gateway ~/19-Open-WebUI ~/20-SearXNG-Crawl4AI ~/21-CrispASR-Audio ~/K8s-OIDC-Provider"
pause