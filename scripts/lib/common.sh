#!/usr/bin/env bash
# ============================================================
# Setup_Server - Biblioteca comum (log, UI, progresso e entrada)
# Chamada por: setup_install.sh, scripts/pre-work.sh,
#              scripts/services/unbound.sh e módulos futuros
#
# Uso: defina LOG_TAG antes de sourcear (opcional, padrão: SETUP)
#      e LOG_FILE pode ser sobrescrito via ambiente (padrão: /var/log/setup.log)
#
# Funções exportadas para processos filhos (gum spin): log, log_ok,
# log_warn, log_error, erro_ui, avisar_terminal, die.
# ============================================================

# Fonte única de versão do projeto: atualize aqui a cada mudança relevante.
PROJECT_VERSION="${PROJECT_VERSION:-0.1.1}"
export PROJECT_VERSION

LOG_FILE="${LOG_FILE:-/var/log/setup.log}"
export LOG_FILE
LOG_TAG="${LOG_TAG:-SETUP}"
export LOG_TAG

# Cores (fallback sem gum)
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

# -------------------------
# Log e mensagens ao usuário
# -------------------------
# Detalhes vão somente para o log; o terminal mostra só o progresso.
log() {
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [%s] [INFO] %s\n' "$ts" "$LOG_TAG" "$*" >>"$LOG_FILE"
}

log_ok() {
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [%s] [ OK] %s\n' "$ts" "$LOG_TAG" "$*" >>"$LOG_FILE"
    if command -v gum >/dev/null 2>&1; then
        gum style --foreground 46 "  ✓ $*"
    else
        echo -e "  ${GREEN}✓${NC} $*"
    fi
}

log_warn() {
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [%s] [AVISO] %s\n' "$ts" "$LOG_TAG" "$*" >>"$LOG_FILE"
    echo -e "  ${YELLOW}[AVISO]${NC} $*" >&2
}

avisar_terminal() {
    if command -v gum >/dev/null 2>&1; then
        gum style --foreground 245 "  → $*"
    else
        echo -e "  ${CYAN}→${NC} $*"
    fi
}

erro_ui() {
    if command -v gum >/dev/null 2>&1; then
        gum style --foreground 196 "  ✗ $*"
    else
        echo -e "  ${RED}✗${NC} $*" >&2
    fi
}

log_error() {
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [%s] [ERRO] %s\n' "$ts" "$LOG_TAG" "$*" >>"$LOG_FILE"
    erro_ui "$*"
}

die() {
    log_error "$*"
    echo -e "  ${YELLOW}Detalhes completos em: ${LOG_FILE}${NC}" >&2
    exit 1
}

export -f log log_ok log_warn log_error erro_ui avisar_terminal die

require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        echo "${1:-Este script deve ser executado como root.}" >&2
        exit 1
    fi
}

# Cabeçalho padronizado no /var/log/setup.log.
# Uso: init_log "<titulo>" ["Linha extra: valor" ...]
init_log() {
    local title="$1" start_time executed_by line
    shift

    touch "$LOG_FILE" 2>/dev/null || {
        echo "Não foi possível criar ${LOG_FILE}" >&2
        exit 1
    }
    chmod 640 "$LOG_FILE" 2>/dev/null || true

    start_time="$(date '+%Y-%m-%d %H:%M:%S')"
    executed_by="root (UID ${EUID})"
    if [[ -n "${SUDO_USER:-}" ]]; then
        executed_by="root (via sudo de ${SUDO_USER})"
    fi

    {
        echo "==============================================================================="
        echo " Setup_Server :: ${title} v${PROJECT_VERSION}"
        echo " Iniciado em  : ${start_time}"
        echo " Executado por: ${executed_by}"
        for line in "$@"; do
            echo " ${line}"
        done
        echo " Log          : ${LOG_FILE}"
        echo "==============================================================================="
    } >>"$LOG_FILE"
}

# -------------------------
# Progresso e execução de etapas
# -------------------------
step() {
    STEP_CURRENT=$((STEP_CURRENT + 1))
    local pct=$(( STEP_CURRENT * 100 / STEP_TOTAL ))
    local title="$1"

    log "[${STEP_CURRENT}/${STEP_TOTAL} | ${pct}%] ${title}"
    if command -v gum >/dev/null 2>&1; then
        printf "  %s  %s\n" \
            "$(gum style --foreground 39 --bold "[${STEP_CURRENT}/${STEP_TOTAL} | ${pct}%]")" \
            "$(gum style --foreground 252 "$title")"
    else
        echo -e "  ${BOLD}${CYAN}[${STEP_CURRENT}/${STEP_TOTAL} | ${pct}%]${NC} ${title}"
    fi
}

# Executa um comando enviando toda a saída detalhada para o LOG_FILE;
# enquanto roda, o gum spin mantém um indicador animado no terminal.
# Retorna 0/1 (sem encerrar o script); use run_step ou run_step_soft.
run_step_core() {
    local title="$1"
    shift

    log "Executando: ${title}"
    # shellcheck disable=SC2016
    # A expansao e feita pelo bash filho (gum spin)
    if command -v gum >/dev/null 2>&1; then
        if gum spin --spinner dot --title "  ${title}" -- \
            bash -c '"${@:2}" >>"$1" 2>&1' _ "$LOG_FILE" "$@"; then
            return 0
        fi
    elif "$@" >>"$LOG_FILE" 2>&1; then
        return 0
    fi
    return 1
}

run_step() {
    local title="$1"
    run_step_core "$@" || die "Falha na etapa: ${title}"
}

run_step_soft() {
    local title="$1"
    if ! run_step_core "$@"; then
        log "Aviso: etapa não fatal falhou: ${title}"
        return 1
    fi
}

# -------------------------
# Entrada interativa (/dev/tty)
# -------------------------
# Descarta bytes residuais no TTY (menu/spinner anterior) antes de ler:
# gum input/choose podem deixar buffers que corrompem a resposta seguinte.
drain_tty() {
    if [[ -r /dev/tty ]]; then
        IFS= read -r -t 0.05 -N 4096 _ </dev/tty 2>/dev/null || true
    fi
}

ask_input() {
    local header="$1" default_value="${2:-}" out=""

    [[ -r /dev/tty ]] || return 1
    drain_tty

    if [[ -n "$default_value" ]]; then
        printf '  %s [%s]: ' "$header" "$default_value" > /dev/tty
    else
        printf '  %s: ' "$header" > /dev/tty
    fi

    if ! IFS= read -r out < /dev/tty; then
        printf '\n' > /dev/tty
        return 1
    fi

    [[ -z "$out" ]] && out="$default_value"
    printf '%s' "$out"
}

pause() {
    echo
    if command -v gum >/dev/null 2>&1; then
        gum style --foreground 245 "Pressione Enter para continuar..."
    else
        echo -e "  ${DIM}Pressione Enter para continuar...${NC}"
    fi
    if [[ -r /dev/tty ]]; then
        drain_tty
        IFS= read -r _ </dev/tty 2>/dev/null || true
    else
        read -r _ || true
    fi
}
