#!/usr/bin/env bash
# ================================================================================
#  [92] PostgreSQL Vector DB & Valkey / Redis Cache Interactive CLI
#  Option 1: PostgreSQL CLI (my-open-webui-db with pgvector)
#  Option 2: Valkey / Redis Cache CLI (litellm-valkey in litellm namespace)
# ================================================================================
set -uo pipefail

if [ -z "${KUBECONFIG:-}" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

connect_postgres() {
  echo ""
  echo "================================================================================"
  echo " [92] Open-WebUI PostgreSQL Command Reference (my-open-webui-db)"
  echo "================================================================================"
  echo "  \l                          List all databases"
  echo "  \c my-open-webui-db         Connect or switch to my-open-webui-db"
  echo "  \dx                         List installed extensions (e.g: pgvector)"
  echo "  \dt                         List all tables and relations"
  echo "  \d chat                     Describe columns and schema of the 'chat' table"
  echo "  SELECT * FROM chat;         Display all stored chat records"
  echo "  \q                          Quit psql and return to Menu"
  echo "================================================================================"
  echo ""
  kubectl exec -it -n open-webui svc/open-webui-postgres-rw -c postgres -- psql -U postgres -d my-open-webui-db
}

connect_valkey() {
  echo ""
  echo "================================================================================"
  echo " [92] Valkey / Redis Cache Command Reference (litellm-valkey)"
  echo "================================================================================"
  echo "  DBSIZE                      Show total number of cached keys"
  echo "  SCAN 0 COUNT 50             List first ~50 cache keys"
  echo "  SCAN 0 MATCH *litellm*      Filter cache keys matching *litellm*"
  echo "  FLUSHALL                    Clear all cached keys"
  echo "  exit                        Quit valkey-cli and return to Menu"
  echo "================================================================================"
  echo ""
  kubectl exec -it -n litellm deploy/litellm-valkey -c valkey -- valkey-cli
}

while true; do
  echo ""
  echo "================================================================================"
  echo " [92] PostgreSQL Vector DB & Valkey Cache CLI"
  echo "================================================================================"
  echo "  [1] PostgreSQL (my-open-webui-db with pgvector)"
  echo "  [2] Valkey Cache (litellm valkey-cli)"
  echo ""
  read -r -p "Select database CLI [Blank to Return]: " sel
  case "${sel^^}" in
    "") exit 0 ;;
    1) connect_postgres ;;
    2) connect_valkey ;;
    *) echo "[ERROR] Invalid selection." ;;
  esac
done