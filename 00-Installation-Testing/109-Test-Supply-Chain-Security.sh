#!/usr/bin/env bash
set -uo pipefail

if [ -z "${KUBECONFIG:-}" ]; then
  if [ -r "$HOME/.kube/config" ]; then
    export KUBECONFIG="$HOME/.kube/config"
  elif [ -r "/etc/rancher/k3s/k3s.yaml" ]; then
    export KUBECONFIG="/etc/rancher/k3s/k3s.yaml"
  fi
fi

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0

log_pass() { echo -e "[PASS] $1"; PASS_COUNT=$((PASS_COUNT + 1)); }
log_warn() { echo -e "[WARN] $1"; WARN_COUNT=$((WARN_COUNT + 1)); }
log_fail() { echo -e "[FAIL] $1"; FAIL_COUNT=$((FAIL_COUNT + 1)); }
log_info() { echo -e "[INFO] $1"; }
fail_exit() { echo -e "[FAIL] $1"; exit 1; }

print_summary() {
  local title="$1"
  echo ""
  echo "================================================================================"
  echo " Summary: $title"
  echo " Passed: $PASS_COUNT | Warnings: $WARN_COUNT | Failed: $FAIL_COUNT"
  echo "================================================================================"
  if [ "$FAIL_COUNT" -gt 0 ]; then
    exit 1
  fi
}

check_cluster() {
  if ! kubectl get nodes >/dev/null 2>&1; then
    fail_exit "Cannot connect to Kubernetes cluster via KUBECONFIG=${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"
  fi
}

echo "================================================================================"
echo " [109] Software & AI Model Supply-Chain Security Audit"
echo " Scope: Image Digest Pinning, CVE/SBOM Scan, GGUF Integrity & Pickle Detection"
echo "================================================================================"

check_cluster

MODELS_DIR="${MODELS_DIR:-/opt/models}"
MANIFEST_FILE="${MANIFEST_FILE:-$MODELS_DIR/SHA256SUMS.verified}"

# 1. Container Image Immutability & Registry Pinning Audit
echo ""
echo "=== 1. Container Image Immutability (:latest vs @sha256 Pinning) ==="
IMG_AUDIT=$(kubectl get pods -A -o json | python3 -c '
import sys, json
d = json.load(sys.stdin)
latest_imgs = set()
unpinned_digest = set()
all_imgs = set()
for p in d.get("items", []):
    ns = p["metadata"]["namespace"]
    if ns == "kube-system": continue
    for c in p.get("spec", {}).get("containers", []):
        img = c.get("image", "")
        all_imgs.add(img)
        if img.endswith(":latest") or (":" not in img and "@sha256:" not in img):
            latest_imgs.add(f"{ns} -> {img}")
        if "@sha256:" not in img:
            unpinned_digest.add(img)
print(f"TOTAL|{len(all_imgs)}")
print(f"LATEST|{len(latest_imgs)}|" + "; ".join(sorted(latest_imgs)[:5]))
print(f"NODIGEST|{len(unpinned_digest)}")
')

TOTAL_IMGS=$(echo "$IMG_AUDIT" | grep "^TOTAL|" | cut -d'|' -f2)
LATEST_CNT=$(echo "$IMG_AUDIT" | grep "^LATEST|" | cut -d'|' -f2)
LATEST_LIST=$(echo "$IMG_AUDIT" | grep "^LATEST|" | cut -d'|' -f3-)
NODIGEST_CNT=$(echo "$IMG_AUDIT" | grep "^NODIGEST|" | cut -d'|' -f2)

if [ "${LATEST_CNT:-0}" -eq 0 ]; then
  log_pass "Image Tag Hygiene: Zero application pods using mutable ':latest' tag (checked $TOTAL_IMGS images)."
else
  log_fail "Supply-Chain Risk: $LATEST_CNT workload(s) use mutable ':latest' tag ($LATEST_LIST)."
fi

if [ "${NODIGEST_CNT:-0}" -eq 0 ]; then
  log_pass "Image Digest Pinning: 100% of images pinned with immutable @sha256 digests."
else
  log_warn "Image Digest Pinning: $NODIGEST_CNT/$TOTAL_IMGS images use version tags without @sha256 digest lock."
fi

# 2. Container Vulnerability & Dependency Poisoning Scan (Trivy)
echo ""
echo "=== 2. Container CVE & Dependency Poisoning Scan (Trivy) ==="
if command -v trivy >/dev/null 2>&1; then
  CORE_IMGS=$(kubectl get pods -n litellm -o jsonpath='{.items[0].spec.containers[0].image}' 2>/dev/null)
  if [ -n "$CORE_IMGS" ]; then
    log_info "Scanning core gateway image ($CORE_IMGS) for CRITICAL CVEs..."
    CRIT_CVES=$(trivy image --severity CRITICAL --quiet --format json "$CORE_IMGS" 2>/dev/null \
      | python3 -c "import sys,json; d=json.load(sys.stdin); print(sum(len(r.get('Vulnerabilities') or []) for r in d.get('Results',[])))" 2>/dev/null || echo "err")
    if [ "$CRIT_CVES" = "0" ]; then
      log_pass "Trivy Scan ($CORE_IMGS): 0 CRITICAL vulnerabilities."
    elif [ "$CRIT_CVES" = "err" ]; then
      log_warn "Trivy scan could not complete for $CORE_IMGS."
    else
      log_fail "Trivy Scan ($CORE_IMGS): Found $CRIT_CVES CRITICAL vulnerability(ies)!"
    fi
  fi
else
  log_warn "Trivy CLI not installed; install 'trivy' to enable automated container CVE & SBOM supply-chain scanning."
fi

# 3. AI Model Supply-Chain: Unsafe Pickle (.pkl/.pt/.bin) Detection
echo ""
echo "=== 3. AI Model Format Safety (Anti-Pickle Deserialization Audit) ==="
if [ -d "$MODELS_DIR" ]; then
  UNSAFE_MODELS=$(find -L "$MODELS_DIR" -maxdepth 3 -type f \( -name "*.pkl" -o -name "*.pickle" -o -name "*.pt" -o -name "*.pth" -o -name "pytorch_model.bin" \) 2>/dev/null || echo "")
  if [ -z "$UNSAFE_MODELS" ]; then
    log_pass "Model Format Safety: Zero unsafe Pickle/PyTorch (.pkl/.pt/.bin) files in $MODELS_DIR (GGUF/Safetensors only)."
  else
    log_fail "Model Supply-Chain Risk: Unsafe Pickle-based model files detected:\n$UNSAFE_MODELS"
  fi
else
  log_warn "Models directory ($MODELS_DIR) not found on host; skipping local model format audit."
fi

# 4. GGUF Model SHA256 Checksum Integrity Verification
echo ""
echo "=== 4. GGUF Model SHA256 Integrity Verification ==="
if [ -d "$MODELS_DIR" ]; then
  GGUF_CNT=$(find -L "$MODELS_DIR" -maxdepth 3 -type f -name "*.gguf" 2>/dev/null | wc -l || echo "0")
  if [ "$GGUF_CNT" -gt 0 ]; then
    if [ -f "$MANIFEST_FILE" ]; then
      if (cd "$MODELS_DIR" && sha256sum -c "$MANIFEST_FILE" >/dev/null 2>&1); then
        log_pass "GGUF Checksum Verification: All models match trusted manifest ($MANIFEST_FILE)."
      else
        log_fail "GGUF Checksum MISMATCH! Model file may be corrupted or tampered in $MODELS_DIR."
      fi
    else
      log_warn "No baseline manifest found at $MANIFEST_FILE ($GGUF_CNT GGUF file(s) present). Generate one via: (cd \"$MODELS_DIR\" && find -L . -maxdepth 3 -type f -name '*.gguf' -exec sha256sum {} + > SHA256SUMS.verified)"
    fi
  else
    log_info "No .gguf files currently in $MODELS_DIR."
  fi
fi

# 5. Python Dependency Pinning & Known-Vulnerability Audit
echo ""
echo "=== 5. Local Python/IaC Dependency Pinning & pip-audit ==="
REQ_FILES=$(find . -maxdepth 3 -name "requirements*.txt" 2>/dev/null || echo "")
if [ -n "$REQ_FILES" ]; then
  UNPINNED=$(grep -hEv '^\s*(#|$)|==|@' $REQ_FILES 2>/dev/null | head -n 5 || echo "")
  if [ -z "$UNPINNED" ]; then
    log_pass "Python Requirements Pinning: All dependencies pinned with exact '==' versions."
  else
    log_warn "Unpinned Python dependencies detected (vulnerable to upstream version poisoning):\n$UNPINNED"
  fi
  if command -v pip-audit >/dev/null 2>&1; then
    for rf in $REQ_FILES; do
      if pip-audit -r "$rf" --progress-spinner off >/dev/null 2>&1; then
        log_pass "pip-audit ($rf): 0 known vulnerable packages."
      else
        log_fail "pip-audit ($rf): Vulnerable dependencies found!"
      fi
    done
  else
    log_warn "pip-audit not installed; skipping Python CVE audit."
  fi
else
  log_info "No requirements*.txt found in current workspace; skipping Python lockfile check."
fi

print_summary "[109] Software & AI Model Supply-Chain Security Audit"