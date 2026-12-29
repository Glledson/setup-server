#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Setup_Server - Script mestre de instalação
# Repositório: https://github.com/Glledson/setup-server
# ============================================================

# -------------------------
# Informações do projeto
# -------------------------
PROJECT_NAME="Setup_Server"
PROJECT_VERSION="0.1.0"
PROJECT_TAGLINE="Automação e instalação de serviços para servidores"
PROJECT_DESCRIPTION="Ferramenta para auxiliar provedores de internet e técnicos de áreas próximas na instalação e configuração de serviços em servidores."
CREATOR_NAME="Gledsom Oliveira"
CONTACT_WHATSAPP="https://wa.me/558596236704"
CONTACT_EMAIL="gledsom.bash@gmail.com"
CONTACT_LINKEDIN="https://www.linkedin.com/in/gledsom-oliveira/"
CONTACT_INSTAGRAM="https://www.instagram.com/glledson_olliver/"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SETUP_DIR="${SETUP_DIR:-/opt/setup-server}"
REPO_URL="${SETUP_REPO_URL:-https://github.com/Glledson/setup-server.git}"
LOG_FILE="/var/log/setup.log"
export LOG_FILE

# -------------------------
# Cores (fallback sem gum)
# -------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
DIM='\033[2m'
NC='\033[0m'

log_info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[  OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[AVISO]${NC} $*"; }
log_error() { echo -e "${RED}[ERRO]${NC} $*" >&2; }

# Registra no log compartilhado (/var/log/setup.log) no mesmo padrão dos módulos
log_file() {
    printf '[%s] [INFO] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >>"$LOG_FILE"
}

die() {
    log_error "$*"
    exit 1
}

# Descarta bytes residuais no TTY (menu/spinner anterior) antes de ler
drain_tty() {
    if [[ -r /dev/tty ]]; then
        IFS= read -r -t 0.05 -N 4096 _ </dev/tty 2>/dev/null || true
    fi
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

# -------------------------
# Validações iniciais
# -------------------------
require_root() {
    if [[ "${EUID}" -ne 0 ]]; then
        die "Este script deve ser executado como root. Use: sudo bash setup_install.sh (ou execute como root)."
    fi
    log_ok "Executando como root."
}

require_debian_13() {
    if [[ ! -f /etc/os-release ]]; then
        die "Não foi possível identificar o sistema operacional (/etc/os-release não encontrado)."
    fi

    # shellcheck source=/dev/null
    . /etc/os-release

    if [[ "${ID:-}" != "debian" ]]; then
        die "Sistema não suportado: ${PRETTY_NAME:-desconhecido}. Este script requer Debian 13."
    fi

    if [[ "${VERSION_ID:-}" != "13" ]]; then
        die "Versão não suportada: Debian ${VERSION_ID:-desconhecida}. Este script requer Debian 13."
    fi

    log_ok "Sistema operacional suportado: ${PRETTY_NAME}."
}

ensure_sudo() {
    if command -v sudo >/dev/null 2>&1; then
        log_ok "sudo já está instalado."
        return 0
    fi

    log_warn "sudo não encontrado. Instalando..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y sudo
    log_ok "sudo instalado com sucesso."
}

ensure_gum() {
    if command -v gum >/dev/null 2>&1; then
        log_ok "gum já está instalado."
        return 0
    fi

    log_warn "gum (Charmbracelet) não encontrado. Instalando..."
    export DEBIAN_FRONTEND=noninteractive

    apt-get update -y
    apt-get install -y --no-install-recommends ca-certificates curl gnupg

    mkdir -p /etc/apt/keyrings
    curl -fsSL https://repo.charm.sh/apt/gpg.key | gpg --dearmor -o /etc/apt/keyrings/charm.gpg
    chmod a+r /etc/apt/keyrings/charm.gpg

    echo "deb [signed-by=/etc/apt/keyrings/charm.gpg] https://repo.charm.sh/apt/ * *" > /etc/apt/sources.list.d/charm.list

    apt-get update -y
    apt-get install -y gum

    if ! command -v gum >/dev/null 2>&1; then
        die "Falha ao instalar o gum. Verifique a conexão com a internet e tente novamente."
    fi

    log_ok "gum instalado com sucesso."
}

ensure_git() {
    if command -v git >/dev/null 2>&1; then
        log_ok "git já está instalado."
        return 0
    fi

    log_warn "git não encontrado. Instalando..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -y
    apt-get install -y git

    if ! command -v git >/dev/null 2>&1; then
        die "Falha ao instalar o git. Verifique a conexão com a internet."
    fi
    log_ok "git instalado com sucesso."
}

# Baixa (ou atualiza) o repositório completo no servidor e passa a usar
# os scripts a partir desse diretório local.
sync_repository() {
    log_info "Sincronizando repositório em ${SETUP_DIR}..."

    if [[ -d "${SETUP_DIR}/.git" ]]; then
        if ! git -C "$SETUP_DIR" pull --ff-only >>"$LOG_FILE" 2>&1; then
            die "Não foi possível atualizar ${SETUP_DIR}. Detalhes em ${LOG_FILE}"
        fi
        log_ok "Repositório atualizado (git pull)."
    else
        mkdir -p "$(dirname "$SETUP_DIR")"
        if ! git clone --depth 1 "$REPO_URL" "$SETUP_DIR" >>"$LOG_FILE" 2>&1; then
            die "Não foi possível clonar ${REPO_URL}. Verifique a conexão. Detalhes em ${LOG_FILE}"
        fi
        log_ok "Repositório baixado em ${SETUP_DIR}."
    fi

    SCRIPT_DIR="$SETUP_DIR"
    log_file "Repositorio sincronizado: ${SETUP_DIR} (${REPO_URL})"
}

# -------------------------
# UI
# -------------------------
show_banner() {
    clear

    if command -v gum >/dev/null 2>&1; then
        local header_content
        header_content="$(printf "%s\n\n%s\n\n%s" \
            "$(gum style --foreground 39 --bold "⚡ ${PROJECT_NAME}")" \
            "$(gum style --foreground 245 "${PROJECT_TAGLINE}  •  v${PROJECT_VERSION}")" \
            "$(gum style --foreground 252 "${PROJECT_DESCRIPTION}")")"

        gum style \
            --border double \
            --border-foreground 39 \
            --padding "1 2" \
            --margin "1 1 0 1" \
            --width 80 \
            "$header_content"

        local contact_content
        contact_content="$(printf "%s\n\n  %s  %s\n  %s  %s\n  %s  %s\n  %s  %s\n  %s  %s" \
            "$(gum style --foreground 245 --bold "CONTATO")" \
            "$(gum style --foreground 81 'Criador   :')" "${CREATOR_NAME}" \
            "$(gum style --foreground 81 'WhatsApp  :')" "${CONTACT_WHATSAPP}" \
            "$(gum style --foreground 81 'E-mail    :')" "${CONTACT_EMAIL}" \
            "$(gum style --foreground 81 'LinkedIn  :')" "${CONTACT_LINKEDIN}" \
            "$(gum style --foreground 81 'Instagram :')" "${CONTACT_INSTAGRAM}")"

        gum style \
            --border rounded \
            --border-foreground 240 \
            --padding "0 2" \
            --margin "0 1 1 1" \
            --width 80 \
            "$contact_content"
    else
        echo -e "${BOLD}${CYAN}"
        echo "╔══════════════════════════════════════════════════════════════════════════════╗"
        printf "║  %-74s  ║\n" "⚡ ${PROJECT_NAME}  v${PROJECT_VERSION}"
        printf "║  %-74s  ║\n" "${PROJECT_TAGLINE}"
        echo "╠══════════════════════════════════════════════════════════════════════════════╣"
        echo -e "${NC}"
        printf "  %s\n\n" "${PROJECT_DESCRIPTION}"
        echo -e "  ${BOLD}Contato${NC}"
        printf "  ${CYAN}%-12s${NC} %s\n" "Criador:" "${CREATOR_NAME}"
        printf "  ${CYAN}%-12s${NC} %s\n" "WhatsApp:" "${CONTACT_WHATSAPP}"
        printf "  ${CYAN}%-12s${NC} %s\n" "E-mail:" "${CONTACT_EMAIL}"
        printf "  ${CYAN}%-12s${NC} %s\n" "LinkedIn:" "${CONTACT_LINKEDIN}"
        printf "  ${CYAN}%-12s${NC} %s\n" "Instagram:" "${CONTACT_INSTAGRAM}"
        echo
        echo -e "${CYAN}╚══════════════════════════════════════════════════════════════════════════════╝${NC}"
    fi
    echo
}

show_section_title() {
    local title="$1"
    local subtitle="${2:-}"

    if command -v gum >/dev/null 2>&1; then
        if [[ -n "$subtitle" ]]; then
            printf "%s  %s\n" \
                "$(gum style --foreground 39 --bold "▸ ${title}")" \
                "$(gum style --foreground 245 "${subtitle}")"
        else
            gum style --foreground 39 --bold "▸ ${title}"
        fi
    else
        echo -e "${BOLD}${CYAN}▸ ${title}${NC}"
        [[ -n "$subtitle" ]] && echo -e "  ${DIM}${subtitle}${NC}"
    fi
    echo
}

show_in_development() {
    local area_name="$1"
    echo
    if command -v gum >/dev/null 2>&1; then
        local msg
        msg="$(printf "%s\n\n%s\n%s" \
            "$(gum style --foreground 214 --bold "🚧  Em desenvolvimento")" \
            "$(gum style --foreground 252 "A área \"${area_name}\" ainda não está disponível.")" \
            "$(gum style --foreground 245 "Em breve estará pronta para uso.")")"

        gum style \
            --border rounded \
            --border-foreground 214 \
            --padding "0 2" \
            --margin "0 1" \
            --width 62 \
            "$msg"
    else
        echo -e "  ${YELLOW}[!]${NC} ${BOLD}🚧 Em desenvolvimento${NC}: a área \"${area_name}\" ainda não está disponível."
        echo -e "      ${DIM}Em breve estará pronta para uso.${NC}"
    fi
    pause
}

run_module_placeholder() {
    local module_name="$1"
    echo
    if command -v gum >/dev/null 2>&1; then
        local msg
        msg="$(printf "%s\n\n%s\n%s" \
            "$(gum style --foreground 214 --bold "📦  Módulo em breve")" \
            "$(gum style --foreground 252 "O módulo \"${module_name}\" ainda não está disponível.")" \
            "$(gum style --foreground 245 "Este recurso será adicionado em uma próxima versão.")")"

        gum style \
            --border rounded \
            --border-foreground 214 \
            --padding "0 2" \
            --margin "0 1" \
            --width 62 \
            "$msg"
    else
        echo -e "  ${YELLOW}[!]${NC} O módulo \"${module_name}\" ainda não está disponível neste repositório."
        echo -e "      ${DIM}Este recurso será adicionado em uma próxima versão.${NC}"
    fi
    pause
}

# -------------------------
# Formatação dos menus
# -------------------------
# Todos os ícones usados são emoji de 2 células (inclui ↩️ para "Voltar"),
# e o texto após eles é preenchido com largura fixa para alinhar as colunas
# de descrição e de status em todos os menus.
MENU_LABEL_WIDTH=44

menu_label() {
    printf '%-10s • %s' "$1" "$2"
}

menu_row() {
    local icon="$1" label="$2" tag="${3:-}"
    local row
    # Remove o variador de emoji (U+FE0F = EF B8 8F em UTF-8): alguns ícones
    # o trazem e outros não, o que deslocaria a coluna em 1 célula no printf.
    # Usa bytes UTF-8 para funcionar independentemente do locale do terminal.
    icon="${icon//$'\xef\xb8\x8f'/}"
    row="$(printf '%s  %-*s' "$icon" "$MENU_LABEL_WIDTH" "$label")"
    [[ -n "$tag" ]] && row+="  ${tag}"
    printf '%s' "$row"
}

print_menu_options() {
    local i=1 item
    for item in "$@"; do
        printf '  %d) %s\n' "$i" "$item"
        i=$((i + 1))
    done
    echo
}

# Menu de escolha única: gum (padrão) ou lista numerada (fallback sem gum).
# Retorna a linha escolhida na variável global MENU_CHOICE.
gum_choose_menu() {
    local header="$1"
    shift
    MENU_CHOICE=""

    if command -v gum >/dev/null 2>&1; then
        MENU_CHOICE="$(gum choose \
            --cursor "➜ " \
            --cursor.foreground="39" \
            --selected.foreground="39" \
            --header.foreground="245" \
            --header.bold \
            --item.foreground="252" \
            --padding="1 2" \
            --header "$header" \
            "$@")" || true
    else
        print_menu_options "$@"
        read -rp "  Opção: " MENU_CHOICE || true
    fi
}

# -------------------------
# Módulos e submenus
# -------------------------
run_module_script() {
    local script="$1" descricao="$2"

    if [[ ! -f "$script" ]]; then
        run_module_placeholder "$descricao"
        return 0
    fi

    if ! bash "$script"; then
        log_warn "O módulo \"${descricao}\" encerrou com erro. Veja ${LOG_FILE}"
    fi
    pause
}

run_pre_work() {
    run_module_script "${SCRIPT_DIR}/scripts/pre-work.sh" "Preparação inicial (PREPARAR)"
}

run_unbound() {
    run_module_script "${SCRIPT_DIR}/scripts/services/unbound.sh" "DNS Recursivo (Unbound + BGP)"
}

menu_servicos() {
    local items=(
        "$(menu_row "🌐" "DNS Recursivo (Unbound + BGP)" "(disponível)")"
        "$(menu_row "📊" "Zabbix" "(em breve)")"
        "$(menu_row "🕒" "NTP" "(em breve)")"
        "$(menu_row "📁" "FTP" "(em breve)")"
        "$(menu_row "↩️" "Voltar ao menu principal")"
    )

    while true; do
        show_banner
        show_section_title "SERVIÇOS" "Instalação e configuração de serviços"

        gum_choose_menu "Qual serviço deseja instalar? (selecione apenas 1)" "${items[@]}"
        local choice="${MENU_CHOICE}"

        case "${choice}" in
            *"DNS Recursivo"*|*"Unbound DNS"*|"1")
                run_unbound
                ;;
            *Zabbix*|"2")
                run_module_placeholder "Zabbix"
                ;;
            *NTP*|"3")
                run_module_placeholder "NTP"
                ;;
            *FTP*|"4")
                run_module_placeholder "FTP"
                ;;
            *Voltar*|"5"|"")
                return 0
                ;;
            *)
                log_warn "Opção inválida: ${choice}"
                sleep 1
                ;;
        esac
    done
}

menu_limpeza() {
    local items=(
        "$(menu_row "🧹" "Remover temporários" "(em breve)")"
        "$(menu_row "🗑️" "Limpar cache de pacotes" "(em breve)")"
        "$(menu_row "↩️" "Voltar ao menu principal")"
    )

    while true; do
        show_banner
        show_section_title "LIMPEZA" "Remoção de temporários e manutenção"

        gum_choose_menu "Escolha uma opção:" "${items[@]}"
        local choice="${MENU_CHOICE}"

        case "${choice}" in
            *"Remover temporários"*|"1")
                show_in_development "LIMPEZA > Remover temporários"
                ;;
            *"Limpar cache de pacotes"*|"2")
                show_in_development "LIMPEZA > Limpar cache de pacotes"
                ;;
            *Voltar*|"3"|"")
                return 0
                ;;
            *)
                log_warn "Opção inválida: ${choice}"
                sleep 1
                ;;
        esac
    done
}

# -------------------------
# Menu principal
# -------------------------
main_menu() {
    local items=(
        "$(menu_row "🛠️"  "$(menu_label "PREPARAR" "Sources, pacotes, SSH e etcs")")"
        "$(menu_row "⚙️"  "$(menu_label "SERVIÇOS" "DNS, Zabbix, NTP, FTP e etcs")")"
        "$(menu_row "🧽"  "$(menu_label "LIMPEZA" "Remover temporários e cache")" "(em breve)")"
        "$(menu_row "🚪"  "$(menu_label "SAIR" "Encerrar o Setup_Server")")"
    )

    while true; do
        show_banner
        show_section_title "Menu principal" "Escolha uma categoria para continuar"

        gum_choose_menu "Selecione uma opção:" "${items[@]}"
        local choice="${MENU_CHOICE}"

        case "${choice}" in
            *PREPARAR*|"1")
                run_pre_work
                ;;
            *SERVIÇOS*|*SERVICOS*|"2")
                menu_servicos
                ;;
            *LIMPEZA*|"3")
                menu_limpeza
                ;;
            *SAIR*|"4"|"")
                echo
                if command -v gum >/dev/null 2>&1; then
                    local bye
                    bye="$(printf "%s\n%s" \
                        "$(gum style --foreground 39 --bold "Até logo!")" \
                        "$(gum style --foreground 245 "Obrigado por usar o ${PROJECT_NAME}.")")"

                    gum style \
                        --border rounded \
                        --border-foreground 39 \
                        --padding "0 2" \
                        --margin "0 1" \
                        "$bye"
                else
                    log_info "Saindo do ${PROJECT_NAME}. Até logo!"
                fi
                echo
                exit 0
                ;;
            *)
                log_warn "Opção inválida: ${choice}"
                sleep 1
                ;;
        esac
    done
}

# -------------------------
# Execução
# -------------------------
main() {
    local start_time executed_by

    touch "$LOG_FILE" 2>/dev/null || die "Não foi possível criar ${LOG_FILE}"
    chmod 640 "$LOG_FILE" 2>/dev/null || true

    start_time="$(date '+%Y-%m-%d %H:%M:%S')"
    executed_by="root (UID ${EUID})"
    [[ -n "${SUDO_USER:-}" ]] && executed_by="root (via sudo de ${SUDO_USER})"

    {
        echo "==============================================================================="
        echo " Setup_Server :: ${PROJECT_NAME} v${PROJECT_VERSION}"
        echo " Iniciado em  : ${start_time}"
        echo " Executado por: ${executed_by}"
        echo " Repositório  : ${REPO_URL}"
        echo " Log          : ${LOG_FILE}"
        echo "==============================================================================="
    } >>"$LOG_FILE"

    clear 2>/dev/null || true
    echo
    if command -v gum >/dev/null 2>&1; then
        printf "%s  %s\n" \
            "$(gum style --foreground 39 --bold "⚡ ${PROJECT_NAME}")" \
            "$(gum style --foreground 245 "Iniciando validações...")"
    else
        echo -e "${BOLD}${CYAN}⚡ ${PROJECT_NAME}${NC} - Iniciando validações..."
    fi
    echo

    require_root
    require_debian_13
    ensure_sudo
    ensure_gum
    ensure_git

    echo
    log_ok "Todas as dependências foram validadas."
    echo

    sync_repository

    echo
    log_ok "Setup pronto em ${SCRIPT_DIR}."
    sleep 1

    main_menu
}

main "$@"
