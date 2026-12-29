#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Setup_Server - Preparação inicial do servidor (PREPARAR)
# Chamado por: setup_install.sh -> scripts/pre-work.sh
#
# Etapas:
#   1. Backup e reorganização dos repositórios Debian 13 (trixie)
#   2. Atualização dos índices e de todos os pacotes instalados
#   3. Instalação dos pacotes essenciais
#   4. Configuração global do bash-completion
#   5. Configuração do /root/.bashrc (aliases, grc, fzf e PS1)
#   6. Banners pré-login (/etc/issue.net) e pós-login (/etc/profile.d)
#   7. Configuração SSH (/etc/ssh/sshd_config) e restart validado
#   8. Adição de chave SSH pública para root (via gum)
#
# Variáveis opcionais:
#   SSH_PORT      - porta do SSH (padrão: 22)
#   SSH_PUB_KEY   - chave pública a adicionar em /root/.ssh/authorized_keys
#                   (se não definida, solicita via gum input)
#
# Log completo: /var/log/setup.log
# ============================================================

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
[[ "$ROOT_DIR" != "/" ]] && ROOT_DIR="${ROOT_DIR%/}"
LOG_FILE="/var/log/setup.log"
SOURCES_LIST="/etc/apt/sources.list"
SCRIPT_NAME="scripts/pre-work.sh"
ISSUE_NET_SRC="${ROOT_DIR}/config/issue.net"
SSH_PORT="${SSH_PORT:-22}"
SSH_CONFIG="/etc/ssh/sshd_config"

PACKAGES=(
    vim
    bash-completion
    fzf
    grc
    curl
    wget
    unzip
    man-db
    htop
    tree
    bmon
    hdparm
    mtr-tiny
    whois
    dnsutils
    net-tools
    ethtool
    rsync
    gnupg
    dnstop
    bind9-dnsutils
    openssh-server
)

RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
NC='\033[0m'

# -------------------------
# Log
# -------------------------
log() {
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [INFO] %s\n' "$ts" "$*" >>"$LOG_FILE"
    if command -v gum >/dev/null 2>&1; then
        gum style --foreground 245 "  → $*"
    else
        echo -e "  ${CYAN}→${NC} $*"
    fi
}

log_ok() {
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [ OK] %s\n' "$ts" "$*" >>"$LOG_FILE"
    if command -v gum >/dev/null 2>&1; then
        gum style --foreground 46 "  ✓ $*"
    else
        echo -e "  ${GREEN}✓${NC} $*"
    fi
}

log_error() {
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [ERRO] %s\n' "$ts" "$*" >>"$LOG_FILE"
    echo -e "  ${RED}✗${NC} $*" >&2
}

die() {
    log_error "$*"
    echo -e "  ${YELLOW}Detalhes completos em: ${LOG_FILE}${NC}" >&2
    exit 1
}

# Executa um comando enviando toda a saída detalhada para o LOG_FILE,
# mostrando no terminal apenas o título da etapa e o resultado.
run_step() {
    local title="$1"
    shift

    log "$title"
    if "$@" >>"$LOG_FILE" 2>&1; then
        return 0
    fi
    die "Falha na etapa: ${title}"
}

# -------------------------
# Etapa 1 - Repositórios
# -------------------------
configurar_sources_debian() {
    local executed_by="$1"
    local timestamp start_time backup_dir old_backup

    timestamp="$(date '+%Y%m%d_%H%M%S')"
    start_time="$(date '+%Y-%m-%d %H:%M:%S')"
    backup_dir="/var/backups/setup-server/${timestamp}"

    log "Backup e reorganização dos repositórios Debian 13 (trixie)"
    mkdir -p "$backup_dir" >>"$LOG_FILE" 2>&1

    if [[ -f "$SOURCES_LIST" ]]; then
        cp -p "$SOURCES_LIST" "${backup_dir}/sources.list" >>"$LOG_FILE" 2>&1
        log "Backup de ${SOURCES_LIST} -> ${backup_dir}/sources.list"
        old_backup="${backup_dir}/sources.list"
    else
        log "${SOURCES_LIST} não existia; será criado"
        old_backup="(nenhum arquivo anterior)"
    fi

    # O Debian 13 usa por padrão /etc/apt/sources.list.d/debian.sources (DEB822).
    # Desativa apenas os arquivos oficiais do Debian para evitar duplicidade,
    # preservando repositórios de terceiros (ex.: charm.list do gum).
    local extra
    for extra in /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list.d/debian.list; do
        if [[ -f "$extra" ]]; then
            mv "$extra" "${backup_dir}/$(basename "$extra")" >>"$LOG_FILE" 2>&1
            log "Desativado ${extra} -> ${backup_dir}/$(basename "$extra") (evita duplicidade)"
        fi
    done

    cat >"$SOURCES_LIST" <<EOF
###############################################################################
# /etc/apt/sources.list - Repositórios Debian 13 (trixie)
# -----------------------------------------------------------------------------
# Alterado em : ${start_time}
# Alterado por: ${SCRIPT_NAME} (Setup_Server)
# Executado por: ${executed_by}
# Backup anterior: ${old_backup}
#
# Observações:
#   - Arquivos oficiais em /etc/apt/sources.list.d/ (debian.sources,
#     debian.list) foram movidos para ${backup_dir} para evitar duplicidade.
#   - Backports permanecem comentados; descomente se precisar.
#   - Não edite manualmente sem fazer backup antes.
###############################################################################

# --- Repositório principal -----------------------------------------------------
deb https://deb.debian.org/debian/ trixie main contrib non-free non-free-firmware
#deb-src https://deb.debian.org/debian/ trixie main contrib non-free non-free-firmware

# --- Segurança -----------------------------------------------------------------
deb https://security.debian.org/debian-security trixie-security main contrib non-free non-free-firmware
#deb-src https://security.debian.org/debian-security trixie-security main contrib non-free non-free-firmware

# --- Atualizações --------------------------------------------------------------
deb https://deb.debian.org/debian trixie-updates main contrib non-free non-free-firmware
#deb-src https://deb.debian.org/debian trixie-updates main contrib non-free non-free-firmware

# --- Debian Trixie Backports ----------------------------------------------------
#deb https://deb.debian.org/debian trixie-backports main contrib non-free non-free-firmware
#deb-src https://deb.debian.org/debian trixie-backports main contrib non-free non-free-firmware
EOF

    log "Novo ${SOURCES_LIST} gravado (${start_time}, por ${SCRIPT_NAME})"
}

step_apt_update() {
    apt-get update -y
}

step_apt_upgrade() {
    DEBIAN_FRONTEND=noninteractive apt-get -y upgrade \
        -o Dpkg::Options::=--force-confdef \
        -o Dpkg::Options::=--force-confold
}

step_apt_install() {
    DEBIAN_FRONTEND=noninteractive apt-get -y install "${PACKAGES[@]}"
}

step_install_openssh() {
    DEBIAN_FRONTEND=noninteractive apt-get -y install openssh-server
}

# -------------------------
# Etapa 4 - bash-completion global
# -------------------------
configurar_bash_completion_global() {
    local bashrc="/etc/bash.bashrc"
    local marcador="# SETUP_BASH_COMPLETION_START"

    log "Configurando bash-completion global"

    # O Debian traz o bloco padrão comentado em /etc/bash.bashrc; por isso
    # verificamos nosso marcador em vez de apenas "bash-completion".
    if ! grep -q "$marcador" "$bashrc" 2>>"$LOG_FILE"; then
        cat >>"$bashrc" <<'EOF'

# SETUP_BASH_COMPLETION_START
# Autocompletar extra
if ! shopt -oq posix; then
  if [ -f /usr/share/bash-completion/bash_completion ]; then
    . /usr/share/bash-completion/bash_completion
  elif [ -f /etc/bash_completion ]; then
    . /etc/bash_completion
  fi
fi
# SETUP_BASH_COMPLETION_END
EOF
        log "bash-completion adicionado a ${bashrc}"
    else
        log "bash-completion já configurado em ${bashrc}"
    fi
}

# -------------------------
# Etapa 5 - .bashrc do root
# -------------------------
configurar_bashrc_root() {
    local root_bashrc="/root/.bashrc"
    local marcador="# SETUP_CUSTOM_ALIASES_START"

    log "Configurando .bashrc do root"

    touch "$root_bashrc"
    if ! grep -q "$marcador" "$root_bashrc" 2>>"$LOG_FILE"; then
        cat >>"$root_bashrc" <<'EOF'

# SETUP_CUSTOM_ALIASES_START
alias grep='grep --color=auto'
alias egrep='egrep --color=auto'
alias ip='ip -c'
alias diff='diff --color=auto'
alias tail='grc tail'
alias ping='grc ping'
alias ps='grc ps'
alias ls='ls $LS_OPTIONS'
alias ll='ls $LS_OPTIONS -l'
alias l='ls $LS_OPTIONS -lha'
export LS_OPTIONS='--color=auto'
eval "$(dircolors)"
if [ -f /usr/share/doc/fzf/examples/key-bindings.bash ]; then
    source /usr/share/doc/fzf/examples/key-bindings.bash
fi
PS1='\[\033[1;32m\]⏻ \u\[\033[0;32m\]@\[\033[1;34m\]\h\[\033[0;34m\][\[\033[1;37m\]\w\[\033[0;34m\]]\[\033[1;32m\]\$\[\033[0m\]'
# SETUP_CUSTOM_ALIASES_END
EOF
        log "Aliases, grc, fzf e PS1 adicionados a ${root_bashrc}"
    else
        log "Personalização já presente em ${root_bashrc}"
    fi
}

# -------------------------
# Etapa 6 - Banners
# -------------------------
configurar_banner_pre_login() {
    log "Configurando banner pré-login (/etc/issue.net)"

    # Usa config/issue.net do repositório quando disponível; caso o script
    # seja executado isoladamente (fora da estrutura do repo), usa o modelo
    # embutido para nunca interromper a preparação.
    if [[ -f "$ISSUE_NET_SRC" ]]; then
        cp "$ISSUE_NET_SRC" /etc/issue.net >>"$LOG_FILE" 2>&1
        log "Banner pré-login copiado de ${ISSUE_NET_SRC}"
    else
        cat > /etc/issue.net <<'EOF'
*******************************************************************************
*                       ACESSO RESTRITO - SETUP_SERVER                         *
*******************************************************************************
*  Apenas usuários autorizados podem acessar este servidor.                    *
*  Atividades são monitoradas e registradas.                                   *
*  Uso indevido pode causar sanções técnicas e/ou administrativas.             *
*******************************************************************************
EOF
        log "Banner pré-login gerado do modelo embutido (${ISSUE_NET_SRC} não encontrado)"
    fi

    chmod 644 /etc/issue.net
}

configurar_banner_pos_login() {
    log "Configurando banner pós-login (/etc/profile.d/setup-banner.sh)"

    cat > /etc/profile.d/setup-banner.sh <<'EOF'
#!/bin/bash

HOSTNAME=$(hostname)
IP=$(hostname -I | awk '{print $1}')
DATA=$(date +"%d/%m/%Y  %H:%M:%S")

TITULO="$HOSTNAME"
LARGURA=48
if (( ${#TITULO} > LARGURA )); then
    TITULO="${TITULO:0:LARGURA}"
fi
ESPACOS=$(( LARGURA - ${#TITULO} ))
ESQ=$(( ESPACOS / 2 ))
DIR=$(( ESPACOS - ESQ ))
BORDA=$(printf '═%.0s' {1..48})

cat << BANNER

╔${BORDA}╗
║$(printf '%*s%s%*s' "$ESQ" '' "$TITULO" "$DIR" '')║
╚${BORDA}╝

IP Local..: $IP
Data/Hora.: $DATA

Acesso restrito. Apenas usuários autorizados.
Atividades são monitoradas e registradas.
Uso indevido pode causar sanções técnicas
e/ou administrativas.

BANNER
EOF
    chmod +x /etc/profile.d/setup-banner.sh
    log "Banner pós-login instalado e marcado como executável"
}

# -------------------------
# Etapa 7 - SSH
# -------------------------
set_sshd_option() {
    local key="$1" value="$2"
    local tmp="${SSH_CONFIG}.setup-tmp"
    local err=""

    if [[ ! -f "$SSH_CONFIG" ]]; then
        die "Arquivo não encontrado: ${SSH_CONFIG} (verifique se o openssh-server está instalado)"
    fi

    # Mantém uma única linha ativa para a opção, comentando duplicatas
    # e preservando os comentários originais do Debian.
    if ! err="$(awk -v k="$key" -v v="$value" '
        BEGIN { done = 0 }
        $0 ~ "^[[:space:]]*" k "[[:space:]]" {
            if (!done) {
                print k " " v
                done = 1
            } else {
                print "# " k " " v " (duplicado comentado por scripts/pre-work.sh)"
            }
            next
        }
        { print }
        END { if (!done) print k " " v }
    ' "$SSH_CONFIG" >"$tmp" 2>&1)"; then
        printf '%s\n' "$err" >>"$LOG_FILE"
        rm -f "$tmp" 2>/dev/null || true
        die "Falha ao processar ${SSH_CONFIG} (opção ${key}): ${err}"
    fi

    if ! chmod --reference="$SSH_CONFIG" "$tmp" >>"$LOG_FILE" 2>&1 ||
       ! mv "$tmp" "$SSH_CONFIG" >>"$LOG_FILE" 2>&1; then
        rm -f "$tmp" 2>/dev/null || true
        die "Falha ao gravar ${SSH_CONFIG} (opção ${key}). Detalhes em ${LOG_FILE}"
    fi
}

configurar_ssh() {
    log "Configurando SSH (${SSH_CONFIG})"

    if [[ ! -f "$SSH_CONFIG" ]]; then
        log "openssh-server ausente; instalando..."
        run_step "Instalando openssh-server..." step_install_openssh
    fi

    set_sshd_option "DebianBanner" "no"
    set_sshd_option "PermitRootLogin" "prohibit-password"
    set_sshd_option "Port" "$SSH_PORT"
    set_sshd_option "Banner" "/etc/issue.net"

    if ! sshd -t >>"$LOG_FILE" 2>&1; then
        die "Erro na configuração SSH (sshd -t falhou). Serviço NÃO foi reiniciado."
    fi

    if ! systemctl restart ssh >>"$LOG_FILE" 2>&1; then
        die "Falha ao reiniciar o serviço ssh."
    fi

    log_ok "SSH reconfigurado (porta ${SSH_PORT})"
}

adicionar_chave_ssh_root() {
    local ssh_dir="/root/.ssh"
    local authorized_keys="${ssh_dir}/authorized_keys"
    local key=""

    log "Configurando chave SSH pública para root"

    mkdir -p "$ssh_dir" >>"$LOG_FILE" 2>&1
    chmod 700 "$ssh_dir"
    touch "$authorized_keys"

    if [[ -n "${SSH_PUB_KEY:-}" ]]; then
        key="$SSH_PUB_KEY"
    elif command -v gum >/dev/null 2>&1; then
        key="$(gum input \
            --header "Chave SSH pública para root" \
            --placeholder "ssh-ed25519 AAAA... (deixe vazio para pular)" \
            --prompt "> " 2>>"$LOG_FILE")" || true
    else
        read -rp "  Cole a chave pública SSH (deixe vazio para pular): " key || true
    fi

    if [[ -n "$key" ]]; then
        if ! grep -Fq -- "$key" "$authorized_keys" 2>>"$LOG_FILE"; then
            printf '%s\n' "$key" >>"$authorized_keys"
            log "Chave SSH adicionada a ${authorized_keys}"
            if command -v gum >/dev/null 2>&1; then
                gum style --foreground 46 "  ✓ Chave SSH adicionada"
            fi
        else
            log "Chave SSH já presente em ${authorized_keys}"
            if command -v gum >/dev/null 2>&1; then
                gum style --foreground 245 "  → Chave SSH já presente"
            fi
        fi
    else
        log "Adição de chave SSH pulada"
    fi

    chmod 600 "$authorized_keys"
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
    if [[ -n "${SUDO_USER:-}" ]]; then
        executed_by="root (via sudo de ${SUDO_USER})"
    fi

    {
        echo "==============================================================================="
        echo " Setup_Server :: ${SCRIPT_NAME}"
        echo " Iniciado em  : ${start_time}"
        echo " Executado por: ${executed_by}"
        echo " Log          : ${LOG_FILE}"
        echo "==============================================================================="
    } >>"$LOG_FILE"

    if command -v gum >/dev/null 2>&1; then
        local banner
        banner="$(printf "%s\n%s" \
            "$(gum style --foreground 39 --bold "🛠️  PREPARAR  •  Pre-work")" \
            "$(gum style --foreground 245 "Repositórios, atualização e pacotes essenciais")")"

        gum style \
            --border rounded \
            --border-foreground 39 \
            --padding "0 2" \
            --margin "0 1" \
            "$banner"
    fi

    # 1 - Repositórios Debian 13
    configurar_sources_debian "$executed_by"

    # 2 - Índices APT
    run_step "Atualizando índices de pacotes (apt-get update)..." step_apt_update

    # 3 - Atualizar pacotes instalados
    run_step "Atualizando todos os pacotes instalados..." step_apt_upgrade

    # 4 - Instalar pacotes essenciais
    run_step "Instalando ${#PACKAGES[@]} pacotes essenciais..." step_apt_install

    # 5 - bash-completion global
    configurar_bash_completion_global

    # 6 - .bashrc do root
    configurar_bashrc_root

    # 7 - Banners pré/pós-login
    configurar_banner_pre_login
    configurar_banner_pos_login

    # 8 - SSH + chave pública do root
    configurar_ssh
    adicionar_chave_ssh_root

    log_ok "Preparação concluída em $(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [FIM] Preparação concluída com sucesso\n' "$(date '+%Y-%m-%d %H:%M:%S')" >>"$LOG_FILE"

    echo
    if command -v gum >/dev/null 2>&1; then
        gum style --foreground 245 "  Log detalhado: ${LOG_FILE}"
    else
        echo -e "  ${CYAN}Log detalhado: ${LOG_FILE}${NC}"
    fi
    echo
}

main "$@"
