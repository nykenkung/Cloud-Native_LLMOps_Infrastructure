#!/usr/bin/env bash
# ================================================================================
#  [93] Open-WebUI PostgreSQL Database Backup, Recovery & Reset
#  Stores SQL backups in ~/OpenWebUI-Backup/<timestamp>.sql
#  Supports portable backup, selective restore with ownership fix, and reset
# ================================================================================
set -uo pipefail

if [ -z "${KUBECONFIG:-}" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

BACKUP_DIR="$HOME/OpenWebUI-Backup"

get_db_user() {
  local u
  u=$(kubectl get secret -n open-webui my-open-webui-postgres-secret -o jsonpath='{.data.username}' 2>/dev/null | base64 -d 2>/dev/null || true)
  if [ -z "$u" ]; then
    echo "[ERROR] Could not read username from secret open-webui/my-open-webui-postgres-secret." >&2
    return 1
  fi
  printf '%s' "$u"
}

reassign_db_ownership() {
  local db_user="$1"
  kubectl exec -n open-webui svc/open-webui-postgres-rw -c postgres -- psql -U postgres -d my-open-webui-db -c "
    CREATE EXTENSION IF NOT EXISTS vector;
    GRANT ALL ON SCHEMA public TO \"${db_user}\";
    DO \$\$
    DECLARE r RECORD;
    BEGIN
      FOR r IN SELECT tablename FROM pg_tables WHERE schemaname = 'public' LOOP
        EXECUTE format('ALTER TABLE public.%I OWNER TO %I', r.tablename, '${db_user}');
      END LOOP;
      FOR r IN SELECT sequence_name FROM information_schema.sequences WHERE sequence_schema = 'public' LOOP
        EXECUTE format('ALTER SEQUENCE public.%I OWNER TO %I', r.sequence_name, '${db_user}');
      END LOOP;
      FOR r IN SELECT table_name FROM information_schema.views WHERE table_schema = 'public' LOOP
        EXECUTE format('ALTER VIEW public.%I OWNER TO %I', r.table_name, '${db_user}');
      END LOOP;
    END \$\$;
  " >/dev/null 2>&1 || true
}

do_backup() {
  mkdir -p "$BACKUP_DIR"
  local ts fname out_path
  ts=$(date +"%Y%m%d-%H%M%S")
  fname="${ts}.sql"
  out_path="${BACKUP_DIR}/${fname}"

  echo ""
  echo "[INFO] Dumping my-open-webui-db from open-webui/svc/open-webui-postgres-rw..."
  if kubectl exec -n open-webui svc/open-webui-postgres-rw -c postgres -- pg_dump -U postgres -d my-open-webui-db --clean --if-exists --no-owner --no-privileges > "$out_path"; then
    if [ -s "$out_path" ]; then
      local sz
      sz=$(du -sh "$out_path" | cut -f1)
      echo "[OK] Database backup saved successfully: ${out_path} (${sz})"
    else
      rm -f "$out_path"
      echo "[FAIL] Backup file was empty and removed."
      return 1
    fi
  else
    rm -f "$out_path"
    echo "[FAIL] pg_dump failed."
    return 1
  fi
}

do_restore() {
  mkdir -p "$BACKUP_DIR"
  shopt -s nullglob
  local files=("${BACKUP_DIR}"/*.sql)
  shopt -u nullglob

  if [ "${#files[@]}" -eq 0 ]; then
    echo ""
    echo "[WARN] No *.sql backup files found in ${BACKUP_DIR}."
    return 0
  fi

  echo ""
  echo "Available SQL Backups in ${BACKUP_DIR}:"
  for i in "${!files[@]}"; do
    local sz mtime
    sz=$(du -sh "${files[$i]}" | cut -f1)
    mtime=$(date -r "${files[$i]}" "+%Y-%m-%d %H:%M:%S" 2>/dev/null || echo "")
    printf "  [%d] %s (%s, %s)\n" "$((i + 1))" "$(basename "${files[$i]}")" "$sz" "$mtime"
  done

  echo ""
  read -r -p "Select backup number to restore [Blank to Cancel]: " sel
  if [ -z "$sel" ]; then
    return 0
  fi
  if ! [[ "$sel" =~ ^[0-9]+$ ]] || [ "$sel" -lt 1 ] || [ "$sel" -gt "${#files[@]}" ]; then
    echo "[ERROR] Invalid selection."
    return 1
  fi

  local target_sql="${files[$((sel - 1))]}"
  echo ""
  echo "[WARNING] Restoring $(basename "$target_sql") will OVERWRITE current my-open-webui-db!"
  read -r -p "Type 'yes' to confirm restore: " confirm
  if [ "$confirm" != "yes" ]; then
    echo "[CANCELLED]"
    return 0
  fi

  local db_user
  db_user=$(get_db_user) || return 1

  echo "[1/5] Scaling open-webui-deploy to 0 replicas..."
  kubectl scale deploy/open-webui-deploy -n open-webui --replicas=0

  echo "[2/5] Recreating clean my-open-webui-db with pgvector (owner: ${db_user})..."
  kubectl exec -n open-webui svc/open-webui-postgres-rw -c postgres -- psql -U postgres -d postgres -c 'DROP DATABASE IF EXISTS "my-open-webui-db" WITH (FORCE);'
  kubectl exec -n open-webui svc/open-webui-postgres-rw -c postgres -- psql -U postgres -d postgres -c "CREATE DATABASE \"my-open-webui-db\" OWNER \"${db_user}\";"
  kubectl exec -n open-webui svc/open-webui-postgres-rw -c postgres -- psql -U postgres -d my-open-webui-db -c "CREATE EXTENSION IF NOT EXISTS vector; GRANT ALL ON SCHEMA public TO \"${db_user}\";"

  echo "[3/5] Importing SQL dump into my-open-webui-db..."
  kubectl exec -i -n open-webui svc/open-webui-postgres-rw -c postgres -- psql -U postgres -d my-open-webui-db < "$target_sql"

  echo "[4/5] Ensuring object ownership (${db_user}) and pgvector privileges..."
  reassign_db_ownership "$db_user"

  echo "[5/5] Scaling open-webui-deploy back to 1 and waiting for readiness..."
  kubectl scale deploy/open-webui-deploy -n open-webui --replicas=1
  kubectl rollout status deploy/open-webui-deploy -n open-webui --timeout=120s
  echo "[OK] Database restored and Open-WebUI restarted successfully."
}

do_reset() {
  echo ""
  echo "================================================================================"
  echo " [FACTORY RESET] Reset Open-WebUI PostgreSQL Database (my-open-webui-db)"
  echo "================================================================================"
  echo "[WARNING] This will permanently DELETE all users, chats, and RAG vectors!"
  read -r -p "Type 'yes' to confirm database reset: " confirm
  if [ "$confirm" != "yes" ]; then
    echo "[CANCELLED] Reset aborted."
    return 0
  fi

  local db_user
  db_user=$(get_db_user) || return 1

  echo "[1/5] Scaling deploy/open-webui-deploy to 0..."
  kubectl scale deploy/open-webui-deploy -n open-webui --replicas=0

  echo "[2/5] Dropping my-open-webui-db..."
  kubectl exec -n open-webui svc/open-webui-postgres-rw -c postgres -- psql -U postgres -d postgres -c 'DROP DATABASE IF EXISTS "my-open-webui-db" WITH (FORCE);'

  echo "[3/5] Creating my-open-webui-db owned by ${db_user}..."
  kubectl exec -n open-webui svc/open-webui-postgres-rw -c postgres -- psql -U postgres -d postgres -c "CREATE DATABASE \"my-open-webui-db\" OWNER \"${db_user}\";"

  echo "[4/5] Enabling pgvector extension & granting schema privileges..."
  kubectl exec -n open-webui svc/open-webui-postgres-rw -c postgres -- psql -U postgres -d my-open-webui-db -c "CREATE EXTENSION IF NOT EXISTS vector; GRANT ALL ON SCHEMA public TO \"${db_user}\";"

  echo "[5/5] Scaling open-webui-deploy back to 1 and waiting for readiness..."
  kubectl scale deploy/open-webui-deploy -n open-webui --replicas=1
  kubectl rollout restart deploy/open-webui-deploy -n open-webui
  kubectl rollout status deploy/open-webui-deploy -n open-webui --timeout=120s
  echo "[OK] Open-WebUI database reset and deployment restarted successfully."
}

while true; do
  echo ""
  echo "================================================================================"
  echo " [93] Open-WebUI PostgreSQL Backup, Recovery & Reset (Dir: $BACKUP_DIR)"
  echo "================================================================================"
  echo " [1] Backup  my-open-webui-db -> ~/OpenWebUI-Backup/<timestamp>.sql"
  echo " [2] Restore my-open-webui-db <- Select from ~/OpenWebUI-Backup/*.sql"
  echo " [3] Factory Reset my-open-webui-db (Drop and Recreate Clean Database)"
  echo ""
  read -r -p "Enter choice [Blank to Return]: " ch
  case "${ch^^}" in
    "") exit 0 ;;
    1) do_backup ;;
    2) do_restore ;;
    3) do_reset ;;
    *) echo "[ERROR] Invalid selection." ;;
  esac
done