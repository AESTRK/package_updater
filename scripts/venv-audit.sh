#!/bin/bash
# Audit des .venv vs matrice — log horodaté FR (+ audit_matrix_refresh.tsv pour MAJ auto).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${PACKAGE_UPDATER_ROOT:-$(cd "$SCRIPT_DIR/.." && pwd)}"
# shellcheck source=../../config_manager/config/scripts/locate_config_root.sh
source "${REPO_ROOT}/../config_manager/config/scripts/locate_config_root.sh"
CONFIG_ROOT="$(locate_alphalagoon_config_root "$REPO_ROOT")"
export ALPHA_LAGOON_CONFIG_ROOT="$CONFIG_ROOT"

if [[ -z "${PROJECTS_ROOT:-}" ]]; then
  _manifest="${CONFIG_ROOT}/generated/launcher_manifest.json"
  if [[ ! -f "$_manifest" ]]; then
    echo "ERREUR: PROJECTS_ROOT absent et launcher_manifest.json introuvable" >&2
    exit 1
  fi
  PROJECTS_ROOT="$(python3 - "$_manifest" <<'PY'
import json, os, sys
with open(sys.argv[1], encoding="utf-8") as f:
    data = json.load(f)
base = data.get("python_base")
if not base:
    raise SystemExit("launcher_manifest.json: python_base manquant")
print(os.path.expanduser(str(base)))
PY
)"
fi
LOG_BASE_DIR="${LOG_BASE_DIR:-$HOME/AlphaLagoon/_logs_XcodeProjects/package_updater}"
# shellcheck source=/dev/null
source "$CONFIG_ROOT/scripts/stack_paths.sh"
DEFAULT_MATRIX="$(stack_pip_matrix)"
REQUIREMENTS_MATRIX="${REQUIREMENTS_MATRIX:-$DEFAULT_MATRIX}"

GREEN=$'\033[32m'
YELLOW=$'\033[33m'
RED=$'\033[31m'
CYAN=$'\033[36m'
BOLD=$'\033[1m'
RESET=$'\033[0m'
NC="$RESET"

# Fichier log CLI (tee) : pas de couleurs. App (PACKAGE_UPDATER_LOG_FILE) : couleurs pour l’UI.
if [[ ! -t 1 && -z "${PACKAGE_UPDATER_LOG_FILE:-}" ]]; then
  GREEN="" YELLOW="" RED="" CYAN="" BOLD="" RESET="" NC=""
fi

log_stamp_fr() { date +'%d-%m-%Y_%H-%M-%S'; }
LOG_PID="${PACKAGE_UPDATER_LOG_PID:-$$}"
mkdir -p "$LOG_BASE_DIR"
LOG_FILE="${PACKAGE_UPDATER_LOG_FILE:-$LOG_BASE_DIR/venv_audit_$(log_stamp_fr)_pid${LOG_PID}.log}"
MATRIX_REFRESH_TSV="${LOG_BASE_DIR}/audit_matrix_refresh.tsv"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/pkgupd_audit.XXXX")"
PROJECT_RECORDS="${WORK_DIR}/project_records.tsv"
trap 'rm -rf "$WORK_DIR"' EXIT

print_line() { printf '%*s\n' 78 '' | tr ' ' '='; }
print_section() { echo ""; print_line; echo "$1"; print_line; }

log_ok() { printf "${GREEN}%s${NC}\n" "$*"; }
log_warn() { printf "${YELLOW}%s${NC}\n" "$*"; }
log_err() { printf "${RED}%s${NC}\n" "$*"; }

INSTALLER_SCRIPTS="${INSTALLER_ROOT:-$(cd "$REPO_ROOT/.." && pwd)/installer}/scripts"
# shellcheck source=../../installer/scripts/resolve-stack-python.sh
if [[ -f "${INSTALLER_SCRIPTS}/resolve-stack-python.sh" ]]; then
  # shellcheck source=/dev/null
  source "${INSTALLER_SCRIPTS}/resolve-stack-python.sh"
fi

resolve_python() {
  if declare -F resolve_stack_python >/dev/null 2>&1; then
    resolve_stack_python && return 0
  fi
  local c
  for c in /opt/homebrew/bin/python3.15 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
    [[ -x "$c" ]] && { echo "$c"; return 0; }
  done
  command -v python3
}

PYTHON_BIN="$(resolve_python)"
if [[ -z "$PYTHON_BIN" || ! -x "$PYTHON_BIN" ]]; then
  echo "ERREUR: Python introuvable pour les comparaisons de versions."
  exit 1
fi

should_skip_dir() {
  case "$(basename "$1")" in
    .venv|__pycache__|.git|.idea) return 0 ;;
    .*) return 0 ;;
  esac
  return 1
}

is_python_project() {
  local dir="$1"
  [[ -f "$dir/main.py" ]] || [[ -f "$dir/requirements.txt" ]] || [[ -f "$dir/pyproject.toml" ]] \
    || [[ -d "$dir/app" ]] || [[ -d "$dir/src" ]]
}

normalize_pkg_name() {
  local spec="$1"
  spec="${spec%%[*]}"
  spec="${spec%%[<>=!~]*}"
  spec="${spec%%;*}"
  echo "$spec" | tr '[:upper:]_' '[:lower:]-' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//'
}

generate_project_requirements() {
  local project="$1" out_file="$2"
  : >"$out_file"
  local line spec projects part
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="$(echo "$line" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [[ -z "$line" || "$line" != *"|"* ]] && continue
    spec="${line%%|*}"
    spec="$(echo "$spec" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    projects="${line#*|}"
    projects="$(echo "$projects" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    if [[ "$projects" == "ALL" || "$projects" == "all" ]]; then
      echo "$spec" >>"$out_file"
      continue
    fi
    IFS=',' read -ra _projs <<< "$projects"
    for part in "${_projs[@]}"; do
      part="$(echo "$part" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
      [[ "$part" == "$project" ]] && echo "$spec" >>"$out_file"
    done
  done <"$REQUIREMENTS_MATRIX"
  sort -u "$out_file" -o "$out_file"
}

get_installed_version() {
  "$1" show "$2" 2>/dev/null | awk -F': ' '/^Version:/{gsub(/^[ \t]+/,"",$2); print $2; exit}' || true
}

get_latest_pypi_version() {
  local venv_pip="$1" pkg="$2" line latest
  line="$("$venv_pip" index versions "$pkg" 2>/dev/null | head -n1)" || true
  latest="$(printf '%s' "$line" | sed -n 's/.*(\(.*\)).*/\1/p')"
  if [[ -z "$latest" ]]; then
    latest="$(printf '%s' "$line" | sed -n 's/.*Available versions: *\([^ ]*\).*/\1/p')"
  fi
  [[ -n "$latest" ]] && printf '%s' "$latest" || printf 'N/A'
}

compare_versions_status() {
  "$PYTHON_BIN" - "$1" "$2" <<'PY' 2>/dev/null || echo "UNKNOWN"
import re, sys
cur, lat = sys.argv[1].strip(), sys.argv[2].strip()
if not cur or cur == "ABSENT":
    print("MISSING"); raise SystemExit
if not lat or lat == "N/A":
    print("UNKNOWN"); raise SystemExit
def norm(v):
    v = v.lower().replace("-", ".")
    parts = []
    for token in re.split(r"[._+]", v):
        if token == "post":
            parts.append(0)
            continue
        m = re.match(r"^(\d+)", token)
        parts.append(int(m.group(1)) if m else 0)
    while len(parts) < 8:
        parts.append(0)
    return tuple(parts[:8])
print("UPDATE" if norm(cur) < norm(lat) else "OK")
PY
}

compare_matrix_target_status() {
  "$PYTHON_BIN" - "$1" "$2" <<'PY' 2>/dev/null || echo "A_VERIFIER"
import re, sys
spec, cur = sys.argv[1].strip(), sys.argv[2].strip()
if not spec or not cur or cur == "ABSENT":
    print("A_VERIFIER"); raise SystemExit
m = re.match(r"^([A-Za-z0-9_.\-]+)\s*([<>=!~]+)\s*([A-Za-z0-9_.!\-+]+)", spec)
if not m:
    print("LIBRE"); raise SystemExit
op, tgt = m.group(2), m.group(3)
def norm(v):
    v = v.lower().replace("-", ".")
    parts = []
    for token in re.split(r"[._+]", v):
        if token == "post":
            parts.append(0)
            continue
        m2 = re.match(r"^(\d+)", token)
        parts.append(int(m2.group(1)) if m2 else 0)
    while len(parts) < 8:
        parts.append(0)
    return tuple(parts[:8])
try:
    cv, tv = norm(cur), norm(tgt)
    if op in {">=", "==", "~="}:
        if cv > tv:
            print("MATRICE_A_RAFRAICHIR")
        elif cv == tv:
            print("OK")
        else:
            print("MATRICE_SUPERIEURE")
    else:
        print("A_VERIFIER")
except Exception:
    print("A_VERIFIER")
PY
}

write_matrix_refresh_row() {
  local project="$1" pkg="$2" spec="$3" current="$4" matrix_status="$5"
  [[ "$matrix_status" != "MATRICE_A_RAFRAICHIR" ]] && return 0
  local suggested="${pkg}>=${current}"
  printf '%s\t%s\t%s\t%s\t%s\n' \
    "$project" "$pkg" "$spec" "$current" "$suggested" >>"$MATRIX_REFRESH_TSV"
}

# Une colonne : installée seule si à jour PyPI, sinon « installée → PyPI ».
format_version_display() {
  local current="$1" latest="$2" status="$3"
  if [[ "$current" == "ABSENT" ]]; then
    if [[ -z "$latest" || "$latest" == "N/A" ]]; then
      echo "ABSENT"
    else
      echo "ABSENT (PyPI $latest)"
    fi
    return 0
  fi
  if [[ "$status" == "OK" ]]; then
    echo "$current"
    return 0
  fi
  if [[ "$status" == "UPDATE" && -n "$latest" && "$latest" != "N/A" ]]; then
    echo "$current → $latest"
    return 0
  fi
  if [[ -n "$latest" && "$latest" != "N/A" ]]; then
    echo "$current / $latest"
  else
    echo "$current"
  fi
}

pick_row_color() {
  local pypi_label="$1" matrix_status="$2"
  if [[ "$pypi_label" == "ABSENT" || "$matrix_status" == "MATRICE_SUPERIEURE" ]]; then
    echo "$RED"
  elif [[ "$pypi_label" == "A_CHECKER" || "$matrix_status" == "MATRICE_A_RAFRAICHIR" ]]; then
    echo "$YELLOW"
  elif [[ "$pypi_label" == "A_VERIFIER" || "$matrix_status" == "A_VERIFIER" ]]; then
    echo "$YELLOW"
  elif [[ "$matrix_status" == "LIBRE" ]]; then
    echo "$CYAN"
  else
    echo "$GREEN"
  fi
}

check_project_package_versions() {
  local project="$1" project_dir="$2" requirements_file="$3"
  local venv_python="$project_dir/.venv/bin/python"
  local venv_pip="$project_dir/.venv/bin/pip"

  echo ""
  echo "[$project]"

  if [[ ! -x "$venv_python" ]]; then
    printf "${RED}%-18s %-24s %-26s %-14s %-24s${RESET}\n" \
      "Package" "Version" "Cible matrice" "Statut PyPI" "Statut Matrice"
    if [[ -s "$requirements_file" ]]; then
      printf "${YELLOW}%-18s %-24s %-26s %-14s %-24s${RESET}\n" \
        "VENV_ABSENT" "ABSENT" "sur matrice" "ERREUR" "VENV_A_INSTALLER"
      echo "  → Installateur : Venv install (rebuild_all_venvs.sh). « Rattacher » ne crée pas le .venv."
    else
      printf "${RED}%-18s %-24s %-26s %-14s %-24s${RESET}\n" \
        "VENV_ABSENT" "ABSENT" "hors matrice" "ERREUR" "RATTACHER_PROJET"
      echo "  → Package Updater : « Rattacher nouveaux projets » puis Venv install."
    fi
    MATRIX_REFRESH_COUNT=$((MATRIX_REFRESH_COUNT + 0))
    PYPI_UPDATE_COUNT=$((PYPI_UPDATE_COUNT + 0))
    return 0
  fi

  if [[ ! -s "$requirements_file" ]]; then
    printf "${YELLOW}%-18s %-24s %-26s %-14s %-24s${RESET}\n" \
      "AUCUNE_MATRICE" "N/A" "N/A" "SANS_MATRICE" "SANS_MATRICE"
    NO_MATRIX_COUNT=$((NO_MATRIX_COUNT + 1))
    return 0
  fi

  printf "%-18s %-24s %-26s %-14s %-24s\n" \
    "Package" "Version" "Cible matrice" "Statut PyPI" "Statut Matrice"
  printf "%-18s %-24s %-26s %-14s %-24s\n" \
    "------------------" "------------------------" "--------------------------" "--------------" "------------------------"

  local spec pkg current latest status matrix_status pypi_label matrix_label color version_col
  while IFS= read -r spec || [[ -n "$spec" ]]; do
    spec="$(echo "$spec" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')"
    [[ -z "$spec" ]] && continue
    pkg="$(normalize_pkg_name "$spec")"
    current="$(get_installed_version "$venv_pip" "$pkg")"
    if [[ -z "$current" ]]; then
      current="ABSENT"
      latest="N/A"
      status="MISSING"
    else
      latest="$(get_latest_pypi_version "$venv_pip" "$pkg")"
      status="$(compare_versions_status "$current" "$latest")"
    fi
    matrix_status="$(compare_matrix_target_status "$spec" "$current")"

    case "$status" in
      OK) pypi_label="A_JOUR" ;;
      UPDATE) pypi_label="A_CHECKER"; PYPI_UPDATE_COUNT=$((PYPI_UPDATE_COUNT + 1)) ;;
      MISSING) pypi_label="ABSENT" ;;
      *) pypi_label="A_VERIFIER" ;;
    esac

    case "$matrix_status" in
      OK) matrix_label="OK" ;;
      MATRICE_A_RAFRAICHIR)
        matrix_label="MIN_A_REMONTER"
        MATRIX_REFRESH_COUNT=$((MATRIX_REFRESH_COUNT + 1))
        ;;
      MATRICE_SUPERIEURE) matrix_label="MATRICE_SUPERIEURE" ;;
      LIBRE) matrix_label="LIBRE" ;;
      *) matrix_label="A_VERIFIER" ;;
    esac

    # PyPI à jour ≠ ligne verte si le >= matrice est en dessous de l'installé.
    if [[ "$matrix_status" == "MATRICE_A_RAFRAICHIR" && "$pypi_label" == "A_JOUR" ]]; then
      pypi_label="OK PyPI"
    fi

    write_matrix_refresh_row "$project" "$pkg" "$spec" "$current" "$matrix_status"
    version_col="$(format_version_display "$current" "$latest" "$status")"
    color="$(pick_row_color "$pypi_label" "$matrix_status")"
    printf "${color}%-18s %-24s %-26s %-14s %-24s${RESET}\n" \
      "$pkg" "$version_col" "$spec" "$pypi_label" "$matrix_label"
  done <"$requirements_file"
}

# PyO3 / maturin — absent de pip_matrix.txt ; requis pour les GUIs backtest / stress test.
BACKTEST_GUI_VENVS=(
  "algo_ma_crossover_backtest_python"
  "algo_rsi_crossover_backtest_python"
  "algo_ma_stress_test_python"
)
NATIVE_EXT_MISSING=0

audit_native_backtest_extensions() {
  print_section "EXTENSIONS NATIVES (hors pip / matrice)"
  echo "Les backtests Python utilisent algo_backtest (Rust + maturin), pas un wheel PyPI."
  echo "Recréer le .venv (pip) ne suffit pas sans build_backtest_extensions."
  echo ""
  local gui venv py missing=0
  for gui in "${BACKTEST_GUI_VENVS[@]}"; do
    venv="$PROJECTS_ROOT/$gui/.venv/bin/python"
    if [[ ! -x "$venv" ]]; then
      printf "${RED}%-36s ABSENT (.venv)${RESET}\n" "[$gui]"
      missing=$((missing + 1))
      continue
    fi
    if "$venv" -c "import algo_backtest" >/dev/null 2>&1; then
      printf "${GREEN}%-36s OK (import algo_backtest)${RESET}\n" "[$gui]"
    else
      printf "${RED}%-36s ABSENT (algo_backtest)${RESET}\n" "[$gui]"
      missing=$((missing + 1))
    fi
  done
  NATIVE_EXT_MISSING=$missing
  echo ""
  if [[ "$missing" -gt 0 ]]; then
    log_warn "$missing venv(s) sans algo_backtest — les GUIs ne démarreront pas depuis le launcher."
    echo "Correctif (installateur Python « .venv · recréer · Tout » inclut l’étape, ou manuel) :"
    echo "  bash \"$(cd "$REPO_ROOT/.." && pwd)/installer/scripts/build_backtest_extensions.sh\""
    echo "  # ou : cd ~/RustroverProjects/algo_backtest && bash scripts/build_python_extension.sh"
  else
    log_ok "Extensions backtest présentes dans les .venv concernés."
  fi
}

discover_projects() {
  local d name
  for d in "$PROJECTS_ROOT"/*; do
    [[ -d "$d" ]] || continue
    should_skip_dir "$d" && continue
    name="$(basename "$d")"
    is_python_project "$d" || continue
    echo "$name"
  done | sort -u
}

MATRIX_REFRESH_COUNT=0
PYPI_UPDATE_COUNT=0
NO_MATRIX_COUNT=0

run_audit() {
  if [[ ! -f "$REQUIREMENTS_MATRIX" ]]; then
    log_err "Matrice introuvable: $REQUIREMENTS_MATRIX"
    exit 1
  fi

  print_section "AUDIT PACKAGES — PACKAGE UPDATER"
  echo "Date           : $(date '+%Y-%m-%d %H:%M:%S %Z')"
  echo "Python         : $PYTHON_BIN"
  echo "Projets        : $PROJECTS_ROOT"
  echo "Matrice        : $REQUIREMENTS_MATRIX"
  echo "Log            : $LOG_FILE"

  printf 'project\tpackage\told_spec\tinstalled\tsuggested_spec\n' >"$MATRIX_REFRESH_TSV"

  : >"$PROJECT_RECORDS"
  local project project_dir req_file
  while IFS= read -r project; do
    [[ -z "$project" ]] && continue
    project_dir="$PROJECTS_ROOT/$project"
    req_file="${WORK_DIR}/requirements_${project}.txt"
    generate_project_requirements "$project" "$req_file"
    printf '%s\t%s\t%s\n' "$project" "$project_dir" "$req_file" >>"$PROJECT_RECORDS"
  done < <(discover_projects)

  print_section "CHECK DES NOUVELLES VERSIONS PACKAGES"
  echo "Objectif : détail par appli + vérifier si la matrice minimale est en retard."
  echo "Colonne Version : installée dans le .venv ; si PyPI plus récent → « installée → PyPI »."
  echo "Aucune mise à jour n'est appliquée par ce bloc."
  echo "Hors scope ici : algo_backtest (voir bloc « EXTENSIONS NATIVES » en fin d'audit)."
  echo "Statut PyPI    : ${GREEN}A_JOUR${RESET} ou ${GREEN}OK PyPI${RESET} / ${YELLOW}A_CHECKER${RESET} / ${RED}ABSENT${RESET} / ${YELLOW}A_VERIFIER${RESET}"
  echo "Statut Matrice : ${GREEN}OK${RESET} / ${YELLOW}MIN_A_REMONTER${RESET} (installé > minimum matrice) / ${RED}MATRICE_SUPERIEURE${RESET} / ${CYAN}LIBRE${RESET}"
  echo "${YELLOW}Jaune${RESET} : souvent PyPI OK mais le >= dans requirements_matrix est trop bas — bouton « Mettre à jour matrice », pas un upgrade .venv."
  while IFS=$'\t' read -r project project_dir req_file; do
    [[ -n "$project" ]] || continue
    check_project_package_versions "$project" "$project_dir" "$req_file"
  done <"$PROJECT_RECORDS"

  print_section "SYNTHÈSE MATRICE À RAFRAÎCHIR"
  if [[ "$MATRIX_REFRESH_COUNT" -gt 0 ]]; then
    log_warn "$MATRIX_REFRESH_COUNT ligne(s) : matrice minimale < version installée."
    echo "Édition manuelle : $REQUIREMENTS_MATRIX"
    echo "Auto             : ./update-matrix-auto.sh"
    echo ""
  else
    log_ok "Aucune cible minimale à rafraîchir."
  fi

  if [[ "$PYPI_UPDATE_COUNT" -gt 0 ]]; then
    echo ""
    log_warn "$PYPI_UPDATE_COUNT package(s) : version PyPI plus récente que l'installé (A_CHECKER)."
    echo "Relancer un venv install dans installer si vous souhaitez upgrader les .venv."
  fi

  audit_native_backtest_extensions

  print_section "RÉSUMÉ FINAL"
  echo "Matrice à rafraîchir (MATRICE_A_RAFRAICHIR) : $MATRIX_REFRESH_COUNT"
  echo "PyPI plus récent (A_CHECKER)                : $PYPI_UPDATE_COUNT"
  echo "Extensions natives backtest manquantes      : $NATIVE_EXT_MISSING"
  echo "Projets sans entrée matrice                 : $NO_MATRIX_COUNT"
  if [[ "$NO_MATRIX_COUNT" -gt 0 ]]; then
    echo "Nouveaux projets                            : utiliser « Rattacher nouveaux projets » dans l'app"
  fi
  echo ""
  log_ok "Audit terminé. Log : $LOG_FILE"
}

if [[ -n "${PACKAGE_UPDATER_LOG_FILE:-}" ]]; then
  run_audit 2>&1
  exit $?
fi
: >"$LOG_FILE"
run_audit 2>&1 | tee -a "$LOG_FILE"
exit "${PIPESTATUS[0]}"
