#!/usr/bin/env bash
# ================================================================================
#  [90] Kubernetes Cluster Interactive Maintenance Menu
#  Full-English Categorized Cluster Inspection & Diagnostics
# ================================================================================
set -uo pipefail

if [ -z "${KUBECONFIG:-}" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

run_cmd() {
  local title="$1"
  shift
  echo ""
  echo ">>> [${title}] $*"
  "$@" || echo "[WARN] Resource not available or command returned non-zero."
}

cat_cluster_topology() {
  echo ""
  echo "================================================================================"
  echo " Category 1: Cluster Topology, Namespaces, StorageClasses & CRDs"
  echo "================================================================================"
  run_cmd "Namespace"                kubectl get ns
  run_cmd "StorageClass"             kubectl get sc
  run_cmd "CNPG / DB Clusters"       kubectl get cluster -A
  run_cmd "CustomResourceDefinition" kubectl get crd
}

cat_workloads() {
  echo ""
  echo "================================================================================"
  echo " Category 2: Compute Workloads, Jobs & Pods"
  echo "================================================================================"
  run_cmd "Deployment"  kubectl get deploy -A
  run_cmd "StatefulSet" kubectl get sts -A
  run_cmd "Job"         kubectl get job -A
  run_cmd "CronJob"     kubectl get cronjob -A
  run_cmd "Pod"         kubectl get pod -A
}

cat_networking() {
  echo ""
  echo "================================================================================"
  echo " Category 3: Networking, Services, Ingress, Policies & Tailscale ProxyGroups"
  echo "================================================================================"
  run_cmd "Service"              kubectl get svc -A
  run_cmd "Ingress"              kubectl get ingress -A
  run_cmd "NetworkPolicy"        kubectl get networkpolicy -A
  run_cmd "Tailscale ProxyGroup" kubectl get pg
}

cat_security_secrets() {
  echo ""
  echo "================================================================================"
  echo " Category 4: External Secrets, Identities & RBAC Permissions"
  echo "================================================================================"
  run_cmd "ClusterSecretStore" kubectl get css
  run_cmd "ExternalSecret"     kubectl get es -A
  run_cmd "ServiceAccount"     kubectl get sa -A
  run_cmd "Role"               kubectl get role -A
  run_cmd "RoleBinding"        kubectl get rolebinding -A
}

cat_config_storage_obs() {
  echo ""
  echo "================================================================================"
  echo " Category 5: ConfigMaps, PVCs, Observability & KEDA Autoscaling"
  echo "================================================================================"
  run_cmd "ConfigMap"             kubectl get cm -A
  run_cmd "PersistentVolumeClaim" kubectl get pvc -A
  run_cmd "ServiceMonitor"        kubectl get servicemonitor -A
  run_cmd "PodMonitor"            kubectl get podmonitor -A
  run_cmd "KEDA ScaledObject"     kubectl get so -A
}

run_all_categories() {
  cat_cluster_topology
  cat_workloads
  cat_networking
  cat_security_secrets
  cat_config_storage_obs
}

show_maintenance_menu() {
  echo ""
  echo "================================================================================"
  echo " [90] Kubernetes Cluster Interactive Maintenance Menu"
  echo "================================================================================"
  echo " [0] Run ALL Categories (Full 23-Resource Cluster Audit)"
  echo " [1] Cluster Topology & Definitions (Namespace, StorageClass, Cluster, CRD)"
  echo " [2] Compute Workloads & Pods       (Deployment, StatefulSet, Job, CronJob, Pod)"
  echo " [3] Networking & Edge Routing      (Service, Ingress, NetworkPolicy, ProxyGroup)"
  echo " [4] Security, Secrets & RBAC       (ClusterSecretStore, ExternalSecret, SA, Role, RoleBinding)"
  echo " [5] Configs, Volumes & Scaling     (ConfigMap, PVC, ServiceMonitor, PodMonitor, ScaledObject)"
  echo ""
  echo -n "Select category (e.g. 0 or 1 2) [Blank to Quit]: "
}

if [ "$#" -ge 1 ]; then
  for arg in "$@"; do
    case "$arg" in
      0) run_all_categories ;;
      1) cat_cluster_topology ;;
      2) cat_workloads ;;
      3) cat_networking ;;
      4) cat_security_secrets ;;
      5) cat_config_storage_obs ;;
      *) echo "[ERROR] Invalid category: $arg" ;;
    esac
  done
  exit 0
fi

while true; do
  show_maintenance_menu
  read -r -a choices || { echo ""; exit 0; }
  if [ "${#choices[@]}" -eq 0 ]; then
    exit 0
  fi
  for c in "${choices[@]}"; do
    case "$c" in
      0) run_all_categories ;;
      1) cat_cluster_topology ;;
      2) cat_workloads ;;
      3) cat_networking ;;
      4) cat_security_secrets ;;
      5) cat_config_storage_obs ;;
      *) echo "[ERROR] Invalid selection '$c'. Enter 0-5." ;;
    esac
  done
done