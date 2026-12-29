#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Setup_Server - Módulo Unbound DNS (SERVIÇOS > Unbound DNS)
# Chamado por: setup_install.sh -> scripts/services/unbound.sh
#
# Fluxo único guiado:
#   1. Instala unbound + dependências
#   2. Pergunta porta, endereços de escuta, redes autorizadas, upstream e bloqueio
#   3. Faz backup da configuração atual
#   4. Grava /etc/unbound/unbound.conf.d/setup-server.conf
#      (e setup-blocklist.conf quando bloqueio for ativado)
#   5. Valida com unbound-checkconf e reinicia o serviço
#   6. Testa a resolução com dig
#
# Variáveis opcionais (pulam as perguntas correspondentes):
#   UNBOUND_PORT           - porta de escuta (padrão: 53)
#   UNBOUND_INTERFACE      - endereços de escuta separados por espaço
#   UNBOUND_ACCESS         - CIDRs autorizados separados por espaço
#   UNBOUND_FORWARD        - upstreams separados por espaço ("none" = recursivo)
#   UNBOUND_BLOCKLIST_FILE - arquivo com domínios a bloquear
#
# Log completo: /var/log/setup.log
# ============================================================

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd -- "${SCRIPT_DIR}/../.." && pwd)"
[[ "$ROOT_DIR" != "/" ]] && ROOT_DIR="${ROOT_DIR%/}"
LOG_FILE="/var/log/setup.log"
SCRIPT_NAME="scripts/services/unbound.sh"

UNBOUND_CONF_DIR="/etc/unbound/unbound.conf.d"
UNBOUND_MAIN_CONF="/etc/unbound/unbound.conf"
SETUP_CONF="${UNBOUND_CONF_DIR}/setup-server.conf"
BLOCKLIST_CONF="${UNBOUND_CONF_DIR}/setup-blocklist.conf"
BACKUP_ROOT="/var/backups/setup-server"

STEP_TOTAL=6
STEP_CURRENT=0

RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
NC='\033[0m'

# -------------------------
# Log e UI
# -------------------------
log() {
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [UNBOUND] [INFO] %s\n' "$ts" "$*" >>"$LOG_FILE"
}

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

log_ok() {
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [UNBOUND] [ OK] %s\n' "$ts" "$*" >>"$LOG_FILE"
    if command -v gum >/dev/null 2>&1; then
        gum style --foreground 46 "  ✓ $*"
    else
        echo -e "  ${GREEN}✓${NC} $*"
    fi
}

avisar_terminal() {
    if command -v gum >/dev/null 2>&1; then
        gum style --foreground 245 "  → $*"
    else
        echo -e "  ${CYAN}→${NC} $*"
    fi
}

log_error() {
    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [UNBOUND] [ERRO] %s\n' "$ts" "$*" >>"$LOG_FILE"
    echo -e "  ${RED}✗${NC} $*" >&2
}

die() {
    log_error "$*"
    echo -e "  ${YELLOW}Detalhes completos em: ${LOG_FILE}${NC}" >&2
    exit 1
}

run_step() {
    local title="$1"
    shift

    log "Executando: ${title}"
    if command -v gum >/dev/null 2>&1; then
        if gum spin --spinner dot --title "  ${title}" -- \
            bash -c '"${@:2}" >>"$1" 2>&1' _ "$LOG_FILE" "$@"; then
            return 0
        fi
    elif "$@" >>"$LOG_FILE" 2>&1; then
        return 0
    fi
    die "Falha na etapa: ${title}"
}

step_apt_install() {
    DEBIAN_FRONTEND=noninteractive apt-get -y install unbound dnsutils iproute2
}
export -f step_apt_install

# -------------------------
# Entrada interativa (TTY direto)
# -------------------------
drain_tty() {
    IFS= read -r -t 0.05 -N 4096 _ </dev/tty 2>/dev/null || true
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

ask_yes_no() {
    local header="$1" default="${2:-n}" resp=""
    [[ -r /dev/tty ]] || return 1

    while true; do
        drain_tty
        printf '  %s [%s]: ' "$header" "$default" > /dev/tty
        if ! IFS= read -r resp < /dev/tty; then
            printf '\n' > /dev/tty
            return 1
        fi
        resp="${resp,,}"
        [[ -z "$resp" ]] && resp="$default"
        case "$resp" in
            s|sim|y|yes) return 0 ;;
            n|nao|não|no) return 1 ;;
            *)
                if command -v gum >/dev/null 2>&1; then
                    gum style --foreground 196 "  ✗ Responda s ou n."
                else
                    echo -e "  ${RED}✗${NC} Responda s ou n." >&2
                fi
                ;;
        esac
    done
}

erro_ui() {
    if command -v gum >/dev/null 2>&1; then
        gum style --foreground 196 "  ✗ $*"
    else
        echo -e "  ${RED}✗${NC} $*" >&2
    fi
}

# -------------------------
# Validações
# -------------------------
validar_porta() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

validar_endereco() {
    local v="$1"
    # IPv4 (com CIDR opcional), IPv6 (com CIDR opcional) ou hostname simples
    [[ "$v" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}(/[0-9]{1,2})?$ ]] && return 0
    [[ "$v" == *:* ]] && return 0
    [[ "$v" =~ ^[A-Za-z0-9][A-Za-z0-9.-]*$ ]] && return 0
    return 1
}

validar_cidr() {
    local v="$1" ip mask
    if [[ "$v" == */* ]]; then
        ip="${v%/*}"
        mask="${v#*/}"
        [[ "$mask" =~ ^[0-9]+$ ]] || return 1
        if [[ "$ip" == *:* ]]; then
            (( 10#$mask <= 128 ))
        else
            (( 10#$mask <= 32 ))
        fi
    else
        validar_endereco "$v"
    fi
}

normalizar_lista() {
    # Converte vírgulas/ponto-e-vírgula/quebras em espaços e remove vazios
    local raw="${1//,/' '}"
    raw="${raw//;/' '}"
    raw="${raw//$'\n'/' '}"
    local item out=""
    for item in $raw; do
        [[ -n "$item" ]] && out+="${out:+ }${item}"
    done
    printf '%s' "$out"
}

normalizar_dominio() {
    local d="$1"
    d="${d,,}"
    d="${d#http://}"
    d="${d#https://}"
    d="${d%%/*}"
    d="${d%%:*}"
    d="${d%.}"
    # Aceita apenas caracteres válidos de domínio
    [[ "$d" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || return 1
    printf '%s.' "$d"
}

# -------------------------
# Etapas
# -------------------------
coletar_configuracao() {
    local entrada=""

    # --- Porta ---
    if [[ -n "${UNBOUND_PORT:-}" ]]; then
        validar_porta "$UNBOUND_PORT" || die "UNBOUND_PORT inválida: ${UNBOUND_PORT}"
        UNBOUND_PORT="$((10#$UNBOUND_PORT))"
        avisar_terminal "Porta veio de UNBOUND_PORT=${UNBOUND_PORT}"
    else
        while true; do
            entrada="$(ask_input "Porta de escuta do Unbound (Ex.: 53 ou 5353)" "53")" \
                || die "Sem terminal para perguntar a porta. Defina UNBOUND_PORT."
            entrada="${entrada//[[:space:]]/}"
            [[ -z "$entrada" ]] && entrada="53"
            if validar_porta "$entrada"; then
                UNBOUND_PORT="$((10#$entrada))"
                break
            fi
            erro_ui "Porta inválida: '${entrada}'. Use um número de 1 a 65535."
        done
    fi

    # --- Endereços de escuta ---
    if [[ -n "${UNBOUND_INTERFACE:-}" ]]; then
        UNBOUND_INTERFACE="$(normalizar_lista "$UNBOUND_INTERFACE")"
        avisar_terminal "Escuta veio de UNBOUND_INTERFACE=${UNBOUND_INTERFACE}"
    else
        while true; do
            entrada="$(ask_input "Endereços de escuta (separados por espaço)" "127.0.0.1 0.0.0.0")" \
                || die "Sem terminal para perguntar os endereços de escuta."
            entrada="$(normalizar_lista "$entrada")"
            [[ -z "$entrada" ]] && entrada="127.0.0.1 0.0.0.0"
            if validar_lista_enderecos "$entrada"; then
                UNBOUND_INTERFACE="$entrada"
                break
            fi
            erro_ui "Endereço inválido. Informe IPs (ex.: 127.0.0.1 0.0.0.0)."
        done
    fi

    # --- Redes autorizadas ---
    if [[ -n "${UNBOUND_ACCESS:-}" ]]; then
        UNBOUND_ACCESS="$(normalizar_lista "$UNBOUND_ACCESS")"
        avisar_terminal "Redes autorizadas vieram de UNBOUND_ACCESS=${UNBOUND_ACCESS}"
    else
        local default_access="127.0.0.0/8 192.168.0.0/16 10.0.0.0/8 172.16.0.0/12 ::1/128"
        while true; do
            entrada="$(ask_input "Redes autorizadas a consultar (CIDR)" "$default_access")" \
                || die "Sem terminal para perguntar as redes autorizadas."
            entrada="$(normalizar_lista "$entrada")"
            [[ -z "$entrada" ]] && entrada="$default_access"
            if validar_lista_cidr "$entrada"; then
                UNBOUND_ACCESS="$entrada"
                break
            fi
            erro_ui "CIDR inválido. Informe redes como 192.168.0.0/16 ou IPs."
        done
    fi

    # --- Upstream (forward-zone) ---
    if [[ -n "${UNBOUND_FORWARD+x}" ]]; then
        UNBOUND_FORWARD="$(normalizar_lista "$UNBOUND_FORWARD")"
        avisar_terminal "Upstream veio de UNBOUND_FORWARD=${UNBOUND_FORWARD:-recursivo}"
    elif ask_yes_no "Usar encaminhamento para DNS upstream (forwarding)?" "s"; then
        while true; do
            entrada="$(ask_input "Servidores DNS upstream (espaço; 'none' = recursivo)" "1.1.1.1 8.8.8.8")" \
                || die "Sem terminal para perguntar os upstreams."
            entrada="$(normalizar_lista "$entrada")"
            [[ -z "$entrada" ]] && entrada="none"
            if [[ "${entrada,,}" == "none" ]]; then
                UNBOUND_FORWARD=""
                break
            fi
            if validar_lista_enderecos "$entrada"; then
                UNBOUND_FORWARD="$entrada"
                break
            fi
            erro_ui "Upstream inválido. Informe IPs (ex.: 1.1.1.1 8.8.8.8) ou 'none'."
        done
    else
        UNBOUND_FORWARD=""
    fi

    # --- Bloqueio opcional de domínios ---
    UNBOUND_BLOCK_DOMAINS=""
    if [[ -n "${UNBOUND_BLOCKLIST_FILE:-}" ]]; then
        [[ -r "$UNBOUND_BLOCKLIST_FILE" ]] || die "Arquivo de blocklist ilegível: ${UNBOUND_BLOCKLIST_FILE}"
        UNBOUND_BLOCK_DOMAINS="$(carregar_blocklist_arquivo "$UNBOUND_BLOCKLIST_FILE")"
        avisar_terminal "Blocklist carregada de ${UNBOUND_BLOCKLIST_FILE}"
    elif ask_yes_no "Ativar bloqueio de domínios (ads/malware)?" "n"; then
        local file_path="" manual=""
        file_path="$(ask_input "Arquivo com lista de domínios (Enter para digitar ou pular)" "")" || true
        file_path="${file_path//[[:space:]]/}"

        if [[ -n "$file_path" ]]; then
            [[ -r "$file_path" ]] || die "Arquivo de blocklist não encontrado: ${file_path}"
            UNBOUND_BLOCK_DOMAINS="$(carregar_blocklist_arquivo "$file_path")"
        else
            manual="$(ask_input "Domínios a bloquear (separados por espaço/vírgula)" "")" || true
            UNBOUND_BLOCK_DOMAINS="$(normalizar_dominios "$manual")"
        fi
        [[ -n "$UNBOUND_BLOCK_DOMAINS" ]] \
            && avisar_terminal "Bloqueio configurado: $(printf '%s' "$UNBOUND_BLOCK_DOMAINS" | wc -w) domínio(s)" \
            || avisar_terminal "Nenhum domínio informado; bloqueio não será criado"
    fi

    log "Parâmetros: porta=${UNBOUND_PORT} escuta='${UNBOUND_INTERFACE}' acesso='${UNBOUND_ACCESS}' upstream='${UNBOUND_FORWARD:-recursivo}' bloqueio='${UNBOUND_BLOCK_DOMAINS:-nao}'"
}

validar_lista_enderecos() {
    local item
    for item in $1; do
        validar_endereco "$item" || return 1
    done
    return 0
}

validar_lista_cidr() {
    local item
    for item in $1; do
        validar_cidr "$item" || return 1
    done
    return 0
}

carregar_blocklist_arquivo() {
    local file="$1" linha dominio out=""
    while IFS= read -r linha || [[ -n "$linha" ]]; do
        linha="${linha%%#*}"
        linha="$(normalizar_lista "$linha")"
        [[ -z "$linha" ]] && continue
        # Suporta formato hosts ("0.0.0.0 dominio.com") ou lista pura
        case "$linha" in
            0.0.0.0\ *|127.0.0.1\ *|::*\ *) linha="${linha#* }" ;;
        esac
        for dominio in $linha; do
            dominio="$(normalizar_dominio "$dominio")" 2>/dev/null || continue
            [[ -n "$dominio" ]] && out+="${out:+ }${dominio}"
        done
    done < "$file"
    printf '%s' "$out"
}

normalizar_dominios() {
    local raw item dominio out=""
    raw="$(normalizar_lista "$1")"
    for item in $raw; do
        dominio="$(normalizar_dominio "$item")" 2>/dev/null || continue
        [[ -n "$dominio" ]] && out+="${out:+ }${dominio}"
    done
    printf '%s' "$out"
}

fazer_backup() {
    local ts backup_dir
    ts="$(date '+%Y%m%d_%H%M%S')"
    backup_dir="${BACKUP_ROOT}/unbound_${ts}"

    mkdir -p "$backup_dir" >>"$LOG_FILE" 2>&1
    if [[ -f "$UNBOUND_MAIN_CONF" ]]; then
        cp -p "$UNBOUND_MAIN_CONF" "${backup_dir}/unbound.conf" >>"$LOG_FILE" 2>&1
        log "Backup de ${UNBOUND_MAIN_CONF} -> ${backup_dir}/unbound.conf"
    fi
    if [[ -d "$UNBOUND_CONF_DIR" ]]; then
        cp -a "$UNBOUND_CONF_DIR" "${backup_dir}/unbound.conf.d" >>"$LOG_FILE" 2>&1
        log "Backup de ${UNBOUND_CONF_DIR} -> ${backup_dir}/unbound.conf.d"
    fi
    UNBOUND_BACKUP_DIR="$backup_dir"
}

garantir_include() {
    # O pacote Debian já inclui unbound.conf.d/*.conf; garante se algum
    # administrador tiver removido a linha.
    if grep -Eq '^[[:space:]]*include:[[:space:]]+.*unbound\.conf\.d' "$UNBOUND_MAIN_CONF" 2>>"$LOG_FILE"; then
        return 0
    fi
    printf '\ninclude: "/etc/unbound/unbound.conf.d/*.conf"\n' >>"$UNBOUND_MAIN_CONF"
    log "include de unbound.conf.d adicionado a ${UNBOUND_MAIN_CONF}"
}

gravar_configuracao() {
    local now do_ip6="no" item

    for item in $UNBOUND_INTERFACE; do
        [[ "$item" == *:* ]] && do_ip6="yes" && break
    done

    now="$(date '+%Y-%m-%d %H:%M:%S')"
    mkdir -p "$UNBOUND_CONF_DIR" >>"$LOG_FILE" 2>&1
    garantir_include

    {
        echo "# -----------------------------------------------------------------------------"
        echo "# /etc/unbound/unbound.conf.d/setup-server.conf"
        echo "# Gerado em : ${now}"
        echo "# Gerado por: ${SCRIPT_NAME} (Setup_Server)"
        echo "# Backup    : ${UNBOUND_BACKUP_DIR}"
        echo "# -----------------------------------------------------------------------------"
        echo "server:"
        echo "    verbosity: 1"
        echo "    port: ${UNBOUND_PORT}"
        for item in $UNBOUND_INTERFACE; do
            echo "    interface: ${item}"
        done
        echo "    do-ip4: yes"
        echo "    do-ip6: ${do_ip6}"
        echo "    do-udp: yes"
        echo "    do-tcp: yes"
        echo "    hide-identity: yes"
        echo "    hide-version: yes"
        echo "    harden-glue: yes"
        echo "    harden-dnssec-stripped: yes"
        echo "    prefetch: yes"
        echo "    cache-min-ttl: 0"
        echo "    cache-max-ttl: 86400"
        echo "    msg-cache-size: 16m"
        echo "    rrset-cache-size: 32m"
        echo "    num-threads: 1"
        for item in $UNBOUND_ACCESS; do
            echo "    access-control: ${item} allow"
        done

        if [[ -n "$UNBOUND_FORWARD" ]]; then
            echo
            echo "forward-zone:"
            echo '    name: "."'
            for item in $UNBOUND_FORWARD; do
                echo "    forward-addr: ${item}"
            done
        fi
    } >"$SETUP_CONF"

    chmod 644 "$SETUP_CONF"
    log "Configuração gravada em ${SETUP_CONF}"

    if [[ -n "$UNBOUND_BLOCK_DOMAINS" ]]; then
        {
            echo "# Lista de bloqueio gerada por ${SCRIPT_NAME} em ${now}"
            for item in $UNBOUND_BLOCK_DOMAINS; do
                echo "local-zone: \"${item}\" always_nxdomain"
            done
        } >"$BLOCKLIST_CONF"
        chmod 644 "$BLOCKLIST_CONF"
        log "Blocklist gravada em ${BLOCKLIST_CONF} ($(printf '%s' "$UNBOUND_BLOCK_DOMAINS" | wc -w) domínios)"
    elif [[ -f "$BLOCKLIST_CONF" ]]; then
        rm -f "$BLOCKLIST_CONF"
        log "Blocklist anterior removida (${BLOCKLIST_CONF})"
    fi
}

validar_e_reiniciar() {
    local conflict=""
    if command -v ss >/dev/null 2>&1; then
        conflict="$(ss -lntup 2>/dev/null | awk -v p=":${UNBOUND_PORT}\$" '$4 ~ p {print $6}')" || true
        if [[ -n "$conflict" ]]; then
            avisar_terminal "Atenção: porta ${UNBOUND_PORT} já está em uso (${conflict})."
            log "Aviso: porta ${UNBOUND_PORT} em uso por ${conflict}"
        fi
    fi

    if ! unbound-checkconf >>"$LOG_FILE" 2>&1; then
        die "unbound-checkconf falhou. Configuração NÃO foi aplicada; veja ${LOG_FILE}"
    fi
    log "unbound-checkconf OK"

    systemctl enable unbound >>"$LOG_FILE" 2>&1 || true
    if ! systemctl restart unbound >>"$LOG_FILE" 2>&1; then
        die "Falha ao reiniciar o serviço unbound. Veja ${LOG_FILE}"
    fi
    log_ok "Unbound ativo na porta ${UNBOUND_PORT}"
}

testar_resolucao() {
    local answer=""
    if command -v dig >/dev/null 2>&1; then
        if answer="$(dig @127.0.0.1 -p "$UNBOUND_PORT" +short +time=2 +tries=1 example.com A 2>>"$LOG_FILE" | head -n 1)"; then
            if [[ -n "$answer" ]]; then
                log "Teste dig @127.0.0.1 -p ${UNBOUND_PORT} example.com A -> ${answer}"
                log_ok "Resolução DNS respondendo (${answer})"
            else
                avisar_terminal "O servidor respondeu, mas sem registro A para example.com (verifique o upstream/firewall)."
                log "Aviso: dig retornou vazio para example.com A"
            fi
        else
            avisar_terminal "Teste de resolução não concluído (verifique firewall/upstream em ${LOG_FILE})."
            log "Aviso: dig falhou"
        fi
    else
        avisar_terminal "dig não disponível; pulando teste de resolução."
    fi
}

main() {
    touch "$LOG_FILE" 2>/dev/null || die "Não foi possível criar ${LOG_FILE}"
    chmod 640 "$LOG_FILE" 2>/dev/null || true

    {
        echo "==============================================================================="
        echo " Setup_Server :: ${SCRIPT_NAME}"
        echo " Iniciado em  : $(date '+%Y-%m-%d %H:%M:%S')"
        echo " Log          : ${LOG_FILE}"
        echo "==============================================================================="
    } >>"$LOG_FILE"

    if command -v gum >/dev/null 2>&1; then
        local banner
        banner="$(printf "%s\n%s" \
            "$(gum style --foreground 39 --bold "🌐  Unbound DNS")" \
            "$(gum style --foreground 245 "Cache recursivo, forwarding e bloqueio opcional")")"

        gum style \
            --border rounded \
            --border-foreground 39 \
            --padding "0 2" \
            --margin "0 1" \
            "$banner"
    fi

    step "Instalando Unbound e dependências"
    run_step "Instalando unbound, dnsutils e iproute2..." step_apt_install

    step "Coletando parâmetros de configuração"
    coletar_configuracao

    step "Backup da configuração atual"
    fazer_backup

    step "Gravando configuração do Setup_Server"
    gravar_configuracao

    step "Validando e reiniciando o serviço"
    validar_e_reiniciar

    step "Testando resolução DNS"
    testar_resolucao

    log_ok "Configuração do Unbound concluída em $(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [UNBOUND] [FIM] Concluido com sucesso\n' "$(date '+%Y-%m-%d %H:%M:%S')" >>"$LOG_FILE"

    echo
    avisar_terminal "Config: ${SETUP_CONF}"
    avisar_terminal "Backup: ${UNBOUND_BACKUP_DIR}"
    avisar_terminal "Log detalhado: ${LOG_FILE}"
    echo
}

main "$@"
