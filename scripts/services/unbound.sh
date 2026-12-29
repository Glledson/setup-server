#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Setup_Server - DNS Recursivo (Unbound) + BGP (FRR)
# Chamado por: setup_install.sh -> scripts/services/unbound.sh
# Baseado em: dns-recursivo.sh v3.2 (Debian 13 Trixie)
#
# Fluxo único guiado (progresso [n/9 | %]):
#   1. Instala Unbound, FRR (repos Debian) e utilitários
#   2. Detecta rede e gera perfil de tuning automático por hardware (CPU/RAM)
#   3. Pergunta o ASN e busca blocos IPv4/IPv6 via RDAP (registro.br)
#   4. Configura loopbacks DNS, sysctl/conntrack, limites systemd e THP
#   5. Gera fragmentos do Unbound (inclui access-control do ASN)
#   6. Ajusta /etc/resolv.conf
#   7. Configura BGP/FRR (preserva bloco RPKI/ROV)
#   8. Valida e reinicia os serviços
#   9. Verificação final (status + dig)
#
# Tuning automático (wiki BPF + NLnet Labs):
#   num-threads = CPUs | slabs = potência de 2 >= threads | rrset = 2 * msg
#   outgoing-range = 2 * num-queries-per-thread | so-reuseport | serve-expired
#   LimitNOFILE calculado por thread + THP desabilitado em x86_64
#
# Variáveis opcionais (pulamos perguntas / sobrescrevem o autotuning):
#   UNBOUND_ASN            - ASN do provedor (ex.: AS262123; 0/none = sem BGP)
#   UNBOUND_ACCESS         - CIDRs extras autorizados no access-control
#   UNBOUND_CONF_DIR       - diretório de fragmentos do Unbound
#   UNBOUND_PROFILE        - força perfil: compacto|medio|robusto|alto-desempenho
#   UNBOUND_THREADS, UNBOUND_SLABS, UNBOUND_MSG_CACHE, UNBOUND_RRSET_CACHE,
#   UNBOUND_OUTGOING_RANGE, UNBOUND_QUERIES_PER_THREAD, UNBOUND_NOFILE,
#   UNBOUND_OUTGOING_NUM_TCP, UNBOUND_INCOMING_NUM_TCP, UNBOUND_SO_RCVBUF,
#   UNBOUND_SO_SNDBUF, UNBOUND_KEY_CACHE, UNBOUND_NEG_CACHE, UNBOUND_INFRA_HOSTS
#   UNBOUND_FORWARD_DOMAINS - domínios específicos encaminhados (padrão: nenhum)
#   UNBOUND_FORWARD_ADDRS  - resolvedores do forward (padrão: 1.1.1.1 8.8.8.8)
#   CLIENT_NET, CONNTRACK_MAX, CONNTRACK_BUCKETS
#
# Log completo: /var/log/setup.log
# ============================================================

LOG_FILE="/var/log/setup.log"
export LOG_FILE
LOG_TAG="UNBOUND"
export LOG_TAG
SCRIPT_NAME="scripts/services/unbound.sh"

RUN_TS="$(date '+%Y%m%d_%H%M%S')"
VERSION="3.3-setup-server"
BACKUP_DIR="/var/backups/setup-server/dns-recursivo_${RUN_TS}"

# IPs fixos dos loopbacks DNS
DNS_LO_IPV4_1="10.10.10.10"
DNS_LO_IPV4_2="10.10.11.11"
DNS_LO_IPV6_1="fc00::10:10:10:10"
DNS_LO_IPV6_2="fc00::10:10:11:11"

UNBOUND_CONF_DIR="${UNBOUND_CONF_DIR:-/etc/unbound/unbound.conf.d}"
UNBOUND_MAIN_CONF="/etc/unbound/unbound.conf"
BLOCKLIST_FILE="/etc/unbound/bloqueio.conf"

STEP_TOTAL=9
STEP_CURRENT=0

RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
BOLD='\033[1m'
NC='\033[0m'

# -------------------------
# Log, progresso e UI
# -------------------------
log() {
    local ts
    [[ -n "${LOG_FILE:-}" ]] || LOG_FILE="/var/log/setup.log"
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [%s] [INFO] %s\n' "$ts" "$LOG_TAG" "$*" >>"$LOG_FILE"
}
export -f log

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
    printf '[%s] [%s] [ OK] %s\n' "$ts" "$LOG_TAG" "$*" >>"$LOG_FILE"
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
    die "Falha na etapa: ${title}"
}

run_step_soft() {
    local title="$1"
    shift

    log "Executando (não fatal): ${title}"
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
    log "Aviso: etapa não fatal falhou: ${title}"
    return 1
}

step_packages() {
    local pacote
    local pacotes=(
        unbound iproute2 dnsutils bind9-dnsutils python3 curl wget
        jq whois ca-certificates gnupg rsync
        frr frr-doc frr-pythontools frr-rpki-rtrlib
    )
    for pacote in "${pacotes[@]}"; do
        if dpkg -s "$pacote" >/dev/null 2>&1; then
            log "Pacote já instalado: ${pacote}"
        else
            log "Instalando pacote: ${pacote}"
            DEBIAN_FRONTEND=noninteractive apt-get -y install "$pacote"
        fi
    done
}
export -f step_packages

# -------------------------
# Entrada interativa (/dev/tty)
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

# -------------------------
# Validações e normalização
# -------------------------
validar_cidr() {
    local v="$1" ip mask oct
    if [[ "$v" == */* ]]; then
        ip="${v%/*}"
        mask="${v#*/}"
        [[ "$mask" =~ ^[0-9]+$ ]] || return 1
    else
        ip="$v"
        mask=""
    fi

    if [[ "$ip" == *:* ]]; then
        # IPv6: apenas hex, ':' e ponto (forma IPv4-mapeada), com >= 2 ':' ou '::'
        local colons
        [[ "$ip" =~ ^[0-9A-Fa-f:.]+$ ]] || return 1
        colons="${ip//[^:]/}"
        { (( ${#colons} >= 2 )) || [[ "$ip" == *::* ]]; } || return 1
        [[ -z "$mask" ]] || (( 10#$mask <= 128 ))
    else
        [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
        for oct in ${ip//./ }; do
            (( 10#$oct <= 255 )) || return 1
        done
        [[ -z "$mask" ]] || (( 10#$mask <= 32 ))
    fi
}

validar_asn() {
    local raw="${1,,}"
    raw="${raw#as}"
    [[ "$raw" =~ ^[0-9]+$ ]] && (( 10#$raw >= 1 && 10#$raw <= 4294967295 ))
}

normalizar_lista() {
    local raw="${1//,/' '}"
    raw="${raw//;/' '}"
    raw="${raw//$'\n'/' '}"
    local -a itens=()
    local item out=""
    read -r -a itens <<< "$raw"
    for item in "${itens[@]}"; do
        [[ -n "$item" ]] && out+="${out:+ }${item}"
    done
    printf '%s' "$out"
}

# Remove caracteres que quebrariam um comentário de configuração
sanitizar_rotulo() {
    local s="$1"
    s="${s//$'\r'/ }"
    s="${s//$'\n'/ }"
    s="${s//$'\t'/ }"
    s="${s//#/ }"
    s="${s//\"/ }"
    s="${s//\'/ }"
    s="$(printf '%s' "$s" | tr -s ' ' | sed 's/^ *//; s/ *$//')"
    printf '%s' "${s:0:64}"
}

# -------------------------
# Backups
# -------------------------
init_backup() {
    mkdir -p "$BACKUP_DIR"
    log "Backups em ${BACKUP_DIR}"
}

backup_file() {
    local file="$1" dest
    [[ -f "$file" ]] || return 0
    dest="${BACKUP_DIR}/$(basename "$file").bak"
    cp -p "$file" "$dest"
    log "Backup: ${file} -> ${dest}"
}

extrair_bloco_rpki() {
    local arquivo="$1"
    [[ -f "$arquivo" ]] || return 0
    awk '/^# >>> RPKI ROV START/ { dentro = 1 }
         dentro { print }
         /^# <<< RPKI ROV END/ { dentro = 0 }' "$arquivo"
}

# -------------------------
# Etapa 2 - Detecção de rede
# -------------------------
collect_network_info() {
    local route_output ipv4_cidr

    route_output="$(ip route show 2>/dev/null)" || true
    PRIMARY_IF="$(echo "$route_output" | awk '/^default/ {print $5; exit}')"
    if [[ -z "$PRIMARY_IF" ]]; then
        PRIMARY_IF="$(ip -4 addr show 2>/dev/null \
            | awk '/^[0-9]+:/ && !/loopback/ {gsub(":",""); print $2; exit}' || true)"
    fi
    [[ -n "$PRIMARY_IF" ]] || die "Não foi possível detectar a interface de rede primária."

    ipv4_address="$(ip -4 addr show "$PRIMARY_IF" | awk '/inet / {split($2,a,"/"); print a[1]; exit}' || true)"
    ipv4_gateway="$(ip route show default dev "$PRIMARY_IF" | awk '/default/ {print $3; exit}' || true)"
    ipv6_address="$(ip -6 addr show "$PRIMARY_IF" scope global | awk '/inet6/ {split($2,a,"/"); print a[1]; exit}' || true)"
    ipv6_gateway="$(ip -6 route show default dev "$PRIMARY_IF" | awk '/default/ {print $3; exit}' || true)"

    [[ -n "$ipv4_address" ]] || die "Não foi possível detectar IPv4 em ${PRIMARY_IF}."
    [[ -n "$ipv4_gateway" ]] || die "Não foi possível detectar o gateway IPv4."

    HAS_IPV6=false
    IPV6_PREFIX=""
    if [[ -n "$ipv6_address" && -n "$ipv6_gateway" ]]; then
        HAS_IPV6=true
        if command -v python3 >/dev/null 2>&1; then
            IPV6_PREFIX="$(python3 -c "
import ipaddress, sys
try:
    print(str(ipaddress.IPv6Network('${ipv6_address}/32', strict=False)))
except Exception:
    sys.exit(1)
" 2>/dev/null)" || IPV6_PREFIX=""
        fi
        [[ -n "$IPV6_PREFIX" ]] || IPV6_PREFIX="$(echo "$ipv6_address" | awk -F: '{printf "%s:%s::/32\n",$1,$2}')"
    else
        log "IPv6 não detectado — configurações IPv6 serão omitidas."
    fi

    CPU_CORES="$(nproc 2>/dev/null || echo 1)"
    CPU_MODEL="$(grep -m1 '^model name' /proc/cpuinfo 2>/dev/null | cut -d: -f2- | sed 's/^ *//')"
    [[ -n "$CPU_MODEL" ]] || CPU_MODEL="$(uname -m)"
    TOTAL_MEM_MB="$(awk '/^MemTotal/{print int($2/1024)}' /proc/meminfo 2>/dev/null)"
    [[ -n "$TOTAL_MEM_MB" && "$TOTAL_MEM_MB" -gt 0 ]] || TOTAL_MEM_MB=4096

    CLIENT_NET="${CLIENT_NET:-}"
    ipv4_cidr="$(ip -4 -o addr show dev "$PRIMARY_IF" | awk '/inet /{print $4; exit}' || true)"
    IPV4_PREFIX="${ipv4_cidr##*/}"
    [[ -n "$IPV4_PREFIX" ]] || IPV4_PREFIX=24
    if [[ -z "$CLIENT_NET" && -n "$ipv4_cidr" ]] && command -v python3 >/dev/null 2>&1; then
        CLIENT_NET="$(python3 -c "import ipaddress;print(ipaddress.IPv4Network('${ipv4_cidr}',strict=False))" 2>/dev/null)" || true
    fi

    log "Interface=${PRIMARY_IF} IPv4=${ipv4_address}/${IPV4_PREFIX} GW=${ipv4_gateway}"
    log "IPv6=${ipv6_address:-nao} GW6=${ipv6_gateway:-nao} Prefixo6=${IPV6_PREFIX:-nao}"
    log "Hardware detectado: CPUs=${CPU_CORES} RAM=${TOTAL_MEM_MB}MB modelo=${CPU_MODEL:-desconhecido}"
    log "CLIENT_NET=${CLIENT_NET:-nao detectada}"

    calcular_perfil_hardware

    avisar_terminal "${PRIMARY_IF}: ${ipv4_address}/${IPV4_PREFIX} (GW ${ipv4_gateway})${HAS_IPV6:+ | IPv6 ${ipv6_address}}"
    avisar_terminal "Perfil ${UNBOUND_PROFILE}: ${UNBOUND_THREADS} threads | cache ${UNBOUND_MSG_CACHE}/${UNBOUND_RRSET_CACHE} | clientes ${CLIENT_NET:-padrão}"
}

# Converte valor de cache Unbound (ex.: 512m, 1g) para MB inteiros.
cache_to_mb() {
    local v="${1,,}" n
    n="${v%[kmg]}"
    [[ "$n" =~ ^[0-9]+$ ]] || return 1
    case "$v" in
        *g) echo $(( n * 1024 )) ;;
        *m) echo "$n" ;;
        *k) echo $(( (n + 1023) / 1024 )) ;;
        *)  echo $(( (n + 1048575) / 1048576 )) ;;
    esac
}

# -------------------------
# Etapa 2 - Autotuning por hardware
# -------------------------
# Referências:
#   - wiki BPF (DNS Recursivo Anycast Hyperlocal): num-threads = CPUs,
#     slabs = potência de 2 próxima, rrset = 2 * msg, outgoing-range = 8192,
#     num-queries-per-thread = 4096, so-rcvbuf/sndbuf = 4m/8m, so-reuseport.
#   - NLnet Labs Performance Tuning: outgoing-range >= 2 * num-queries-per-thread
#     e slabs >= num-threads para reduzir contenção de locks.
calcular_perfil_hardware() {
    local s total_per_thread nofile max_msg_mb msg_mb
    local ov_range="${UNBOUND_OUTGOING_RANGE:-}" ov_qpt="${UNBOUND_QUERIES_PER_THREAD:-}"
    local ov_out_tcp="${UNBOUND_OUTGOING_NUM_TCP:-}" ov_in_tcp="${UNBOUND_INCOMING_NUM_TCP:-}"
    local ov_rbuf="${UNBOUND_SO_RCVBUF:-}" ov_sbuf="${UNBOUND_SO_SNDBUF:-}"
    local ov_key="${UNBOUND_KEY_CACHE:-}" ov_neg="${UNBOUND_NEG_CACHE:-}"
    local ov_infra="${UNBOUND_INFRA_HOSTS:-}"
    [[ -n "${CPU_MODEL:-}" ]] || CPU_MODEL="$(uname -m)"

    UNBOUND_THREADS="${UNBOUND_THREADS:-$CPU_CORES}"
    (( UNBOUND_THREADS > 32 )) && UNBOUND_THREADS=32
    (( UNBOUND_THREADS < 1 )) && UNBOUND_THREADS=1

    if [[ -z "${UNBOUND_SLABS:-}" ]]; then
        s=1
        while (( s < UNBOUND_THREADS )); do s=$(( s * 2 )); done
        UNBOUND_SLABS=$s
    fi

    UNBOUND_PROFILE="${UNBOUND_PROFILE:-}"
    if [[ -z "$UNBOUND_PROFILE" ]]; then
        if (( CPU_CORES <= 2 || TOTAL_MEM_MB <= 2048 )); then
            UNBOUND_PROFILE="compacto"
        elif (( CPU_CORES <= 4 || TOTAL_MEM_MB <= 8192 )); then
            UNBOUND_PROFILE="medio"
        elif (( CPU_CORES <= 15 || TOTAL_MEM_MB <= 32768 )); then
            UNBOUND_PROFILE="robusto"
        else
            UNBOUND_PROFILE="alto-desempenho"
        fi
    fi

    case "$UNBOUND_PROFILE" in
        compacto)
            UNBOUND_MSG_CACHE_MB=64
            UNBOUND_OUTGOING_RANGE=2048
            UNBOUND_QUERIES_PER_THREAD=1024
            UNBOUND_OUTGOING_NUM_TCP=128
            UNBOUND_INCOMING_NUM_TCP=256
            UNBOUND_SO_RCVBUF="1m"
            UNBOUND_SO_SNDBUF="1m"
            UNBOUND_KEY_CACHE="16m"
            UNBOUND_NEG_CACHE="8m"
            UNBOUND_INFRA_HOSTS=20000
            ;;
        medio)
            UNBOUND_MSG_CACHE_MB=256
            UNBOUND_OUTGOING_RANGE=4096
            UNBOUND_QUERIES_PER_THREAD=2048
            UNBOUND_OUTGOING_NUM_TCP=512
            UNBOUND_INCOMING_NUM_TCP=1024
            UNBOUND_SO_RCVBUF="2m"
            UNBOUND_SO_SNDBUF="2m"
            UNBOUND_KEY_CACHE="64m"
            UNBOUND_NEG_CACHE="32m"
            UNBOUND_INFRA_HOSTS=50000
            ;;
        robusto)
            UNBOUND_MSG_CACHE_MB=512
            UNBOUND_OUTGOING_RANGE=8192
            UNBOUND_QUERIES_PER_THREAD=4096
            UNBOUND_OUTGOING_NUM_TCP=1024
            UNBOUND_INCOMING_NUM_TCP=2048
            UNBOUND_SO_RCVBUF="4m"
            UNBOUND_SO_SNDBUF="4m"
            UNBOUND_KEY_CACHE="128m"
            UNBOUND_NEG_CACHE="64m"
            UNBOUND_INFRA_HOSTS=100000
            ;;
        alto-desempenho)
            UNBOUND_MSG_CACHE_MB=1024
            UNBOUND_OUTGOING_RANGE=16384
            UNBOUND_QUERIES_PER_THREAD=8192
            UNBOUND_OUTGOING_NUM_TCP=2048
            UNBOUND_INCOMING_NUM_TCP=4096
            UNBOUND_SO_RCVBUF="8m"
            UNBOUND_SO_SNDBUF="8m"
            UNBOUND_KEY_CACHE="256m"
            UNBOUND_NEG_CACHE="128m"
            UNBOUND_INFRA_HOSTS=200000
            ;;
        *)
            die "Perfil UNBOUND_PROFILE inválido: '${UNBOUND_PROFILE}' (use compacto, medio, robusto ou alto-desempenho)"
            ;;
    esac

    # Sobrescritas explícitas via variáveis de ambiente (documentadas no cabeçalho)
    UNBOUND_OUTGOING_RANGE="${ov_range:-$UNBOUND_OUTGOING_RANGE}"
    UNBOUND_QUERIES_PER_THREAD="${ov_qpt:-$UNBOUND_QUERIES_PER_THREAD}"
    UNBOUND_OUTGOING_NUM_TCP="${ov_out_tcp:-$UNBOUND_OUTGOING_NUM_TCP}"
    UNBOUND_INCOMING_NUM_TCP="${ov_in_tcp:-$UNBOUND_INCOMING_NUM_TCP}"
    UNBOUND_SO_RCVBUF="${ov_rbuf:-$UNBOUND_SO_RCVBUF}"
    UNBOUND_SO_SNDBUF="${ov_sbuf:-$UNBOUND_SO_SNDBUF}"
    UNBOUND_KEY_CACHE="${ov_key:-$UNBOUND_KEY_CACHE}"
    UNBOUND_NEG_CACHE="${ov_neg:-$UNBOUND_NEG_CACHE}"
    UNBOUND_INFRA_HOSTS="${ov_infra:-$UNBOUND_INFRA_HOSTS}"

    # Teto de segurança: msg + rrset(2x) + caches auxiliares não passam de ~25% da RAM.
    max_msg_mb=$(( TOTAL_MEM_MB * 25 / 100 / 3 ))
    (( max_msg_mb < 32 )) && max_msg_mb=32
    (( UNBOUND_MSG_CACHE_MB > max_msg_mb )) && UNBOUND_MSG_CACHE_MB=$max_msg_mb

    UNBOUND_MSG_CACHE="${UNBOUND_MSG_CACHE:-${UNBOUND_MSG_CACHE_MB}m}"
    if [[ -z "${UNBOUND_RRSET_CACHE:-}" ]]; then
        msg_mb="$(cache_to_mb "$UNBOUND_MSG_CACHE" || echo "$UNBOUND_MSG_CACHE_MB")"
        UNBOUND_RRSET_CACHE="$(( msg_mb * 2 ))m"
    fi

    # limite de descritores por thread: portas UDP + buffers TCP + folga
    total_per_thread=$(( UNBOUND_OUTGOING_RANGE + UNBOUND_OUTGOING_NUM_TCP + UNBOUND_INCOMING_NUM_TCP + 256 ))
    nofile=$(( UNBOUND_THREADS * total_per_thread + 4096 ))
    UNBOUND_NOFILE="${UNBOUND_NOFILE:-16384}"
    while (( UNBOUND_NOFILE < nofile && UNBOUND_NOFILE < 1048576 )); do
        UNBOUND_NOFILE=$(( UNBOUND_NOFILE * 2 ))
    done

    CONNTRACK_MAX="${CONNTRACK_MAX:-$(( TOTAL_MEM_MB * 1024 / 2 ))}"
    if (( CONNTRACK_MAX < 1048576 )); then CONNTRACK_MAX=1048576; fi
    if (( CONNTRACK_MAX > 10485760 )); then CONNTRACK_MAX=10485760; fi
    CONNTRACK_BUCKETS="${CONNTRACK_BUCKETS:-$(( CONNTRACK_MAX / 8 ))}"

    log "Perfil=${UNBOUND_PROFILE} threads=${UNBOUND_THREADS} slabs=${UNBOUND_SLABS} LimitNOFILE=${UNBOUND_NOFILE}"
    log "Caches: msg=${UNBOUND_MSG_CACHE} rrset=${UNBOUND_RRSET_CACHE} key=${UNBOUND_KEY_CACHE} neg=${UNBOUND_NEG_CACHE} infra-hosts=${UNBOUND_INFRA_HOSTS}"
    log "Sockets: outgoing-range=${UNBOUND_OUTGOING_RANGE} num-queries-per-thread=${UNBOUND_QUERIES_PER_THREAD} out-tcp=${UNBOUND_OUTGOING_NUM_TCP} in-tcp=${UNBOUND_INCOMING_NUM_TCP} rbuf/sbuf=${UNBOUND_SO_RCVBUF}/${UNBOUND_SO_SNDBUF}"
    log "Conntrack=${CONNTRACK_MAX}/${CONNTRACK_BUCKETS}"
}

# -------------------------
# Etapa 3 - ASN e blocos BGP
# -------------------------
# Consulta RDAP do registro.br (/autnum/<ASN>) e extrai os blocos dos links
# "related" (/ip/<CIDR>); também captura o nome do titular (registrant).
# Se o RDAP não retornar blocos, tenta RIPEstat e depois whois RADB.
consultar_blocos_asn() {
    local asn="$1" numero tmp="" raw="" nome="" prefix="" out="" fonte=""
    numero="${asn#AS}"
    UNBOUND_ASN_PREFIXES=""
    ASN_ORG=""

    tmp="$(mktemp)"
    if curl -fsSL --max-time 15 -H 'Accept: application/rdap+json' \
        "https://rdap.registro.br/autnum/${numero}" -o "$tmp" 2>>"$LOG_FILE"; then
        raw="$(jq -r '.links[]? | select(.rel == "related") | .href // empty' "$tmp" 2>>"$LOG_FILE" \
            | sed -n 's|.*/ip/||p' | sort -u)" || true
        nome="$(jq -r '.entities[]? | select(.roles // [] | index("registrant")) | .vcardArray[1][]? | select(.[0] == "fn") | .[3] // empty' "$tmp" 2>>"$LOG_FILE" \
            | sed -n '1p')" || true
        [[ -n "$nome" ]] && ASN_ORG="$nome"
        if [[ -n "$raw" ]]; then
            fonte="RDAP registro.br"
            log "RDAP registro.br: $(printf '%s' "$raw" | wc -w) prefixo(s) para ${asn}${ASN_ORG:+ (${ASN_ORG})}"
        else
            log "RDAP registro.br sem blocos related para ${asn}; tentando RIPEstat"
        fi
    else
        log "RDAP registro.br indisponível para ${asn}; tentando RIPEstat"
    fi
    rm -f "$tmp"

    if [[ -z "$raw" ]]; then
        tmp="$(mktemp)"
        if curl -fsSL --max-time 20 \
            "https://stat.ripe.net/data/announced-prefixes/data.json?resource=${asn}" \
            -o "$tmp" 2>>"$LOG_FILE"; then
            raw="$(jq -r 'select(.status == "ok") | .data.prefixes[].prefix' "$tmp" 2>>"$LOG_FILE" | sort -u)" || true
            [[ -n "$raw" ]] && fonte="RIPEstat"
            log "RIPEstat: $(printf '%s' "$raw" | wc -w) prefixo(s) para ${asn}"
        else
            log "RIPEstat indisponível para ${asn}; tentando whois RADB"
        fi
        rm -f "$tmp"
    fi

    if [[ -z "$raw" ]] && command -v whois >/dev/null 2>&1; then
        raw="$(whois -h whois.radb.net -- "-i origin ${asn}" 2>>"$LOG_FILE" \
            | awk '/^(route|route6):/ {print $2}' | sort -u)" || true
        [[ -n "$raw" ]] && fonte="whois RADB"
        log "whois RADB: $(printf '%s' "$raw" | wc -w) prefixo(s) para ${asn}"
    fi

    for prefix in $raw; do
        if validar_cidr "$prefix"; then
            out+="${out:+ }${prefix}"
        fi
    done
    UNBOUND_ASN_PREFIXES="$out"
    [[ -n "$fonte" ]] && log "Fonte dos blocos de ${asn}: ${fonte}"
}

collect_asn() {
    local entrada="" asn_num=""

    if [[ -n "${UNBOUND_ASN:-}" ]]; then
        entrada="$UNBOUND_ASN"
    else
        entrada="$(ask_input "ASN do provedor (ex.: AS262123; 0 ou none para pular BGP)" "")" \
            || die "Sem terminal para perguntar o ASN. Defina UNBOUND_ASN=0 (sem BGP) ou UNBOUND_ACCESS."
    fi

    entrada="$(normalizar_lista "$entrada")"
    entrada="${entrada%% *}"
    entrada="${entrada//[[:space:]]/}"

    if [[ -z "$entrada" || "${entrada,,}" == "none" || "${entrada,,}" == "sem" || \
          "${entrada,,}" == "nao" || "${entrada,,}" == "não" || "$entrada" =~ ^0+$ ]]; then
        ASN=""
        UNBOUND_ASN_PREFIXES=""
        avisar_terminal "BGP desativado — libere as redes manualmente se necessário"
        log "ASN/ BGP pulado; nenhum bloco consultado"
        return 0
    fi

    if ! validar_asn "$entrada"; then
        die "ASN inválido: '${entrada}' (use AS<n> ou apenas o número)"
    fi

    asn_num="${entrada,,}"
    asn_num="${asn_num#as}"
    ASN="$((10#$asn_num))"

    avisar_terminal "Consultando blocos IPv4/IPv6 de AS${ASN} via RDAP (registro.br)..."
    log "Consulta RDAP/ASN para AS${ASN}"
    consultar_blocos_asn "AS${ASN}"

    local v4=0 v6=0 p
    for p in $UNBOUND_ASN_PREFIXES; do
        [[ "$p" == *:* ]] && v6=$((v6 + 1)) || v4=$((v4 + 1))
    done

    if (( v4 + v6 > 0 )); then
        avisar_terminal "AS${ASN}${ASN_ORG:+ (${ASN_ORG})}: ${v4} bloco(s) IPv4 e ${v6} bloco(s) IPv6 liberados no Unbound"
        log "Blocos AS${ASN}${ASN_ORG:+ (${ASN_ORG})}: ${v4} IPv4, ${v6} IPv6"
    else
        avisar_terminal "Nenhum bloco encontrado para AS${ASN}; use UNBOUND_ACCESS se precisar liberar redes"
        log "Aviso: nenhum prefixo obtido para AS${ASN}"
    fi
}

# -------------------------
# Etapa 4 - Loopbacks e kernel
# -------------------------
configure_loopbacks() {
    mkdir -p /etc/network/interfaces.d
    backup_file "/etc/network/interfaces.d/loopback.conf"

    cat > /etc/network/interfaces.d/loopback.conf << EOF
# Loopback aliases para serviço DNS — gerado por ${SCRIPT_NAME} v${VERSION}
auto lo:0
iface lo:0 inet static
    address ${DNS_LO_IPV4_1}/32

auto lo:1
iface lo:1 inet static
    address ${DNS_LO_IPV4_2}/32
EOF

    if $HAS_IPV6; then
        cat >> /etc/network/interfaces.d/loopback.conf << EOF

# IPv6 loopbacks
iface lo inet6 static
    address ${DNS_LO_IPV6_1}/128
    address ${DNS_LO_IPV6_2}/128
EOF
        run_step_soft "Ativando loopback IPv6 ${DNS_LO_IPV6_1}..." \
            ip -6 addr replace "${DNS_LO_IPV6_1}/128" dev lo || true
        run_step_soft "Ativando loopback IPv6 ${DNS_LO_IPV6_2}..." \
            ip -6 addr replace "${DNS_LO_IPV6_2}/128" dev lo || true
    fi

    run_step_soft "Subindo lo:0..." ifup lo:0 || true
    run_step_soft "Subindo lo:1..." ifup lo:1 || true
    run_step_soft "Ativando loopback IPv4 ${DNS_LO_IPV4_1}..." \
        ip addr replace "${DNS_LO_IPV4_1}/32" dev lo || true
    run_step_soft "Ativando loopback IPv4 ${DNS_LO_IPV4_2}..." \
        ip addr replace "${DNS_LO_IPV4_2}/32" dev lo || true

    for ip in "$DNS_LO_IPV4_1" "$DNS_LO_IPV4_2"; do
        if ip addr show lo | grep -q "$ip"; then
            log "Loopback ${ip} ativo"
        else
            log "Aviso: loopback ${ip} não detectado — será ativado no próximo boot"
        fi
    done
}

configure_kernel() {
    backup_file "/etc/sysctl.d/99-isp-tuning.conf"

    cat > /etc/sysctl.d/99-isp-tuning.conf << SYSCTL
# ISP Tuning — ${SCRIPT_NAME}
vm.swappiness=10
vm.vfs_cache_pressure=50

net.core.rmem_max=2147483647
net.core.wmem_max=2147483647
net.ipv4.tcp_rmem=4096 87380 2147483647
net.ipv4.tcp_wmem=4096 65536 2147483647

net.netfilter.nf_conntrack_max=${CONNTRACK_MAX}

net.ipv4.ip_forward=1
net.ipv6.conf.all.forwarding=1

net.ipv4.conf.all.rp_filter=1
net.ipv4.conf.default.rp_filter=1
net.ipv4.conf.all.accept_redirects=0
net.ipv6.conf.all.accept_redirects=0
net.ipv4.conf.all.send_redirects=0
SYSCTL

    mkdir -p /etc/modules-load.d /etc/modprobe.d
    local mod_conf="/etc/modules-load.d/conntrack.conf"
    if ! grep -q "^nf_conntrack$" "$mod_conf" 2>/dev/null; then
        echo "nf_conntrack" >> "$mod_conf"
    fi
    printf 'options nf_conntrack hashsize=%s\n' "$CONNTRACK_BUCKETS" \
        > /etc/modprobe.d/setup-conntrack.conf

    run_step_soft "Carregando nf_conntrack..." modprobe nf_conntrack || true
    run_step_soft "Aplicando sysctl..." sysctl --system || true

    # 'options nf_conntrack hashsize' só vale no carregamento do módulo.
    # Se o módulo já estava carregado, aplica o tamanho da tabela em runtime.
    local hashsize_sysfs="/sys/module/nf_conntrack/parameters/hashsize"
    if [[ -w "$hashsize_sysfs" ]]; then
        if printf '%s\n' "$CONNTRACK_BUCKETS" > "$hashsize_sysfs" 2>>"$LOG_FILE"; then
            log "Conntrack buckets aplicados em runtime: $(cat "$hashsize_sysfs" 2>/dev/null || echo "$CONNTRACK_BUCKETS")"
        else
            log "Aviso: não foi possível ajustar hashsize em runtime (aplicado no próximo boot)"
        fi
    else
        log "Conntrack buckets: ${CONNTRACK_BUCKETS} (será aplicado no próximo boot; módulo já carregado)"
    fi
}

# Ajusta limites do systemd para o número de FDs calculado pelo perfil
configure_systemd_tuning() {
    local dropin="/etc/systemd/system/unbound.service.d/10-setup-tuning.conf"
    mkdir -p "$(dirname "$dropin")"
    backup_file "$dropin"
    cat > "$dropin" << EOF
# Gerado por ${SCRIPT_NAME} v${VERSION} — perfil ${UNBOUND_PROFILE}
[Service]
LimitNOFILE=${UNBOUND_NOFILE}
LimitMEMLOCK=infinity
EOF
    run_step_soft "Recarregando systemd..." systemctl daemon-reload || true
    log "systemd drop-in: ${dropin} (LimitNOFILE=${UNBOUND_NOFILE}, LimitMEMLOCK=infinity)"
}

# Desabilita THP em AMD64 (recomendação wiki BPF / issue NLnet Labs #724)
configure_thp() {
    local thp="/sys/kernel/mm/transparent_hugepage/enabled"
    local unit="/etc/systemd/system/disable-thp.service"
    [[ "$(uname -m)" == "x86_64" && -e "$thp" ]] || return 0

    backup_file "$unit"
    cat > "$unit" << 'EOF'
[Unit]
Description=Desabilita Transparent Huge Pages (THP) para Unbound
After=network.target

[Service]
Type=oneshot
ExecStart=/bin/sh -c "echo never > /sys/kernel/mm/transparent_hugepage/enabled"
ExecStart=/bin/sh -c "echo never > /sys/kernel/mm/transparent_hugepage/defrag"
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF
    run_step_soft "Recarregando systemd (THP)..." systemctl daemon-reload || true
    run_step_soft "Desabilitando THP..." systemctl enable --now disable-thp || true
    log "THP desabilitado via disable-thp.service"
}

# -------------------------
# Etapa 5 - Unbound
# -------------------------
# Monta os blocos de access-control do ASN (com comentário identificador)
# e das redes extras (UNBOUND_ACCESS), sem duplicatas e com colunas alinhadas.
gerar_blocos_acl() {
    local -a asn_cidrs=() extra_cidrs=()
    local p linha cidr_width=19 asn_acl="" extra_acl=""
    local asn_org_limpa="" asn_label=""
    declare -A vistos=()

    BLOCO_ACL_ASN=""
    BLOCO_ACL_EXTRA=""

    for p in $UNBOUND_ASN_PREFIXES; do
        if validar_cidr "$p"; then
            asn_cidrs+=("$p")
            vistos["$p"]=1
        fi
    done
    for p in $(normalizar_lista "${UNBOUND_ACCESS:-}"); do
        if validar_cidr "$p"; then
            if [[ -n "${vistos[$p]:-}" ]]; then
                log "CIDR duplicado ignorado no access-control: ${p}"
            else
                extra_cidrs+=("$p")
                vistos["$p"]=1
            fi
        else
            log "Aviso: CIDR ignorado no access-control: ${p}"
        fi
    done

    for p in "${asn_cidrs[@]}" "${extra_cidrs[@]}"; do
        (( ${#p} > cidr_width )) && cidr_width=${#p}
    done

    if [[ -n "${ASN:-}" ]]; then
        asn_org_limpa="$(sanitizar_rotulo "${ASN_ORG:-}")"
        asn_label="[AS${ASN}]${asn_org_limpa:+ ${asn_org_limpa}}"
        for p in "${asn_cidrs[@]}"; do
            printf -v linha '    access-control: %-*s allow  # %s\n' "$cidr_width" "$p" "$asn_label"
            asn_acl+="$linha"
        done
    fi
    for p in "${extra_cidrs[@]}"; do
        printf -v linha '    access-control: %-*s allow  # UNBOUND_ACCESS\n' "$cidr_width" "$p"
        extra_acl+="$linha"
    done

    if [[ -n "$asn_acl" ]]; then
        BLOCO_ACL_ASN="
    # >>> Blocos de AS${ASN}${asn_org_limpa:+ (${asn_org_limpa})} — RDAP registro.br
${asn_acl}    # <<< Fim AS${ASN}
"
    fi
    if [[ -n "$extra_acl" ]]; then
        BLOCO_ACL_EXTRA="
    # >>> Redes extras (UNBOUND_ACCESS)
${extra_acl}    # <<< Fim redes extras
"
    fi
}

write_unbound_fragment() {
    local nome="$1"
    local destino="${UNBOUND_CONF_DIR}/${nome}"
    backup_file "$destino"
    cat > "$destino"
    chmod 644 "$destino"
}

configure_unbound() {
    local iface_ipv6="" outgoing_ipv6="" acl_ipv6="" do_ip6="no"
    local legado="${UNBOUND_CONF_DIR}/setup.conf"

    mkdir -p "$UNBOUND_CONF_DIR" /var/log/unbound /var/lib/unbound
    touch /var/log/unbound/unbound.log "$BLOCKLIST_FILE"
    chown -R unbound:unbound /var/log/unbound/ /var/lib/unbound/

    if [[ -f "$legado" ]]; then
        backup_file "$legado"
        rm -f "$legado"
        log "Configuração monolítica antiga removida: ${legado}"
    fi

    # O Debian 13 já traz 'include-toplevel: "/etc/unbound/unbound.conf.d/*.conf"'
    # em /etc/unbound/unbound.conf. Um 'include:' extra duplica TODOS os fragmentos
    # e faz o unbound-checkconf falhar (interface: 127.0.0.1 present twice).
    if grep -Eq '^[[:space:]]*include-toplevel:[[:space:]]+.*unbound\.conf\.d' "$UNBOUND_MAIN_CONF" 2>>"$LOG_FILE"; then
        if grep -Eq '^[[:space:]]*include:[[:space:]]+.*unbound\.conf\.d' "$UNBOUND_MAIN_CONF" 2>>"$LOG_FILE"; then
            backup_file "$UNBOUND_MAIN_CONF"
            sed -i -E '/^[[:space:]]*include:[[:space:]]+.*unbound\.conf\.d/d' "$UNBOUND_MAIN_CONF"
            log "include duplicado removido de ${UNBOUND_MAIN_CONF} (include-toplevel já presente)"
        fi
    elif ! grep -Eq '^[[:space:]]*include(-toplevel)?:[[:space:]]+.*unbound\.conf\.d' "$UNBOUND_MAIN_CONF" 2>>"$LOG_FILE"; then
        backup_file "$UNBOUND_MAIN_CONF"
        printf '\ninclude: "/etc/unbound/unbound.conf.d/*.conf"\n' >>"$UNBOUND_MAIN_CONF"
        log "include de unbound.conf.d adicionado a ${UNBOUND_MAIN_CONF}"
    fi

    if ! run_step_soft "Baixando root hints..." \
        wget -q --timeout=10 --tries=2 -O /etc/unbound/named.cache \
            https://www.internic.net/domain/named.cache; then
        if [[ -s /usr/share/dns/root.hints ]]; then
            cp /usr/share/dns/root.hints /etc/unbound/named.cache
            log "Root hints copiados de /usr/share/dns/root.hints (pacote dns-root-data)"
        else
            log "Aviso: root hints indisponíveis; Unbound usará a lista embutida/auth-zone"
        fi
    fi

    cat > /etc/logrotate.d/unbound << 'LOGROTATE'
/var/log/unbound/unbound.log {
    weekly
    missingok
    rotate 4
    compress
    notifempty
    create 640 unbound unbound
    postrotate
        systemctl kill -s HUP unbound.service 2>/dev/null || true
    endscript
}
LOGROTATE

    if $HAS_IPV6; then
        do_ip6="yes"
        iface_ipv6="
    interface: ::1
    interface: ${DNS_LO_IPV6_1}
    interface: ${DNS_LO_IPV6_2}"
        outgoing_ipv6="
    outgoing-interface: ${ipv6_address}"
        acl_ipv6="
    access-control: ::1/128 allow
    access-control: ${DNS_LO_IPV6_1}/128 allow
    access-control: ${DNS_LO_IPV6_2}/128 allow
    access-control: ${IPV6_PREFIX} allow
    access-control: ::/0 refuse"
    fi

    write_unbound_fragment "10-network.conf" << EOF
# Gerenciado por ${SCRIPT_NAME} — não edite manualmente
# 10-network.conf — interfaces, protocolos e interface de saída
server:
    interface: 127.0.0.1
    interface: ${DNS_LO_IPV4_1}
    interface: ${DNS_LO_IPV4_2}${iface_ipv6}
    interface-automatic: no

    outgoing-interface: ${ipv4_address}${outgoing_ipv6}

    do-ip4: yes
    do-ip6: ${do_ip6}
    do-udp: yes
    do-tcp: yes
    deny-any: yes
EOF

    gerar_blocos_acl

    write_unbound_fragment "20-acl.conf" << EOF
# Gerenciado por ${SCRIPT_NAME} — não edite manualmente
# 20-acl.conf — controle de acesso às consultas (blocos do ASN comentados)
server:
    access-control: 127.0.0.1/32        allow
    access-control: ${DNS_LO_IPV4_1}/32 allow
    access-control: ${DNS_LO_IPV4_2}/32 allow
    access-control: ${ipv4_address}/${IPV4_PREFIX} allow
    access-control: 100.64.0.0/10       allow
    access-control: 192.168.0.0/16      allow
    access-control: 172.16.0.0/12       allow
    access-control: 10.0.0.0/8          allow
${BLOCO_ACL_ASN}${BLOCO_ACL_EXTRA}    access-control: 0.0.0.0/0           refuse${acl_ipv6}
EOF

    write_unbound_fragment "30-performance.conf" << EOF
# Gerenciado por ${SCRIPT_NAME} — não edite manualmente
# 30-performance.conf — perfil ${UNBOUND_PROFILE} (${CPU_CORES} CPUs / ${TOTAL_MEM_MB}MB RAM)
server:
    num-threads: ${UNBOUND_THREADS}
    so-reuseport: yes

    outgoing-range: ${UNBOUND_OUTGOING_RANGE}
    num-queries-per-thread: ${UNBOUND_QUERIES_PER_THREAD}
    outgoing-num-tcp: ${UNBOUND_OUTGOING_NUM_TCP}
    incoming-num-tcp: ${UNBOUND_INCOMING_NUM_TCP}
    so-rcvbuf: ${UNBOUND_SO_RCVBUF}
    so-sndbuf: ${UNBOUND_SO_SNDBUF}

    edns-buffer-size: 1232
    msg-cache-size: ${UNBOUND_MSG_CACHE}
    msg-cache-slabs: ${UNBOUND_SLABS}
    rrset-cache-size: ${UNBOUND_RRSET_CACHE}
    rrset-cache-slabs: ${UNBOUND_SLABS}
    infra-cache-slabs: ${UNBOUND_SLABS}
    key-cache-slabs: ${UNBOUND_SLABS}
    key-cache-size: ${UNBOUND_KEY_CACHE}
    neg-cache-size: ${UNBOUND_NEG_CACHE}
    infra-cache-numhosts: ${UNBOUND_INFRA_HOSTS}
EOF

    write_unbound_fragment "40-logging.conf" << EOF
# Gerenciado por ${SCRIPT_NAME} — não edite manualmente
# 40-logging.conf — logs e estatísticas
server:
    verbosity: 1
    logfile: "/var/log/unbound/unbound.log"
    use-syslog: no
    log-time-ascii: yes
    log-queries: no
    statistics-interval: 0
    statistics-cumulative: no
    extended-statistics: yes
EOF

    local root_hints=""
    if [[ -s /etc/unbound/named.cache ]]; then
        root_hints='    root-hints: "/etc/unbound/named.cache"'
    fi

    write_unbound_fragment "50-paths.conf" << EOF
# Gerenciado por ${SCRIPT_NAME} — não edite manualmente
# 50-paths.conf — chroot, usuário, diretórios e root hints
server:
    chroot: ""
    username: "unbound"
    directory: "/etc/unbound"
    pidfile: "/var/run/unbound.pid"
${root_hints}
EOF

    # Garante a trust anchor da raiz mesmo se o fragmento padrão do Debian
    # (root-auto-trust-anchor-file.conf) não estiver presente.
    local trust_anchor_line=""
    if ! grep -Eq '^[[:space:]]*auto-trust-anchor-file:' "${UNBOUND_CONF_DIR}"/*.conf 2>/dev/null; then
        trust_anchor_line='    auto-trust-anchor-file: "/var/lib/unbound/root.key"'
        if [[ ! -s /var/lib/unbound/root.key ]] && command -v unbound-anchor >/dev/null 2>&1; then
            run_step_soft "Criando trust anchor DNSSEC..." \
                unbound-anchor -a /var/lib/unbound/root.key || true
        fi
    fi

    write_unbound_fragment "60-dnssec.conf" << EOF
# Gerenciado por ${SCRIPT_NAME} — não edite manualmente
# 60-dnssec.conf — validação DNSSEC (habilitada) e rigor de segurança
server:
    module-config: "respip validator iterator"
    val-clean-additional: yes
    val-log-level: 1
    harden-algo-downgrade: yes
    harden-glue: yes
    harden-dnssec-stripped: yes
    harden-below-nxdomain: yes
    aggressive-nsec: yes
${trust_anchor_line}
EOF

    write_unbound_fragment "70-resolver.conf" << EOF
# Gerenciado por ${SCRIPT_NAME} — não edite manualmente
# 70-resolver.conf — comportamento do resolvedor e cache
server:
    hide-identity: yes
    hide-version: yes
    unwanted-reply-threshold: 10000000
    prefetch: yes
    prefetch-key: yes
    serve-expired: yes
    serve-expired-ttl: 86400
    cache-min-ttl: 60
    cache-max-ttl: 86400
    qname-minimisation: yes
    rrset-roundrobin: yes
    minimal-responses: yes
EOF

    write_unbound_fragment "80-blocklist.conf" << EOF
# Gerenciado por ${SCRIPT_NAME} — não edite manualmente
# 80-blocklist.conf — include da blocklist local
server:
    include: ${BLOCKLIST_FILE}
EOF

    # Encaminhamento condicional: DESATIVADO por padrão.
    # Nunca encaminhe "." (todo o tráfego) para DNS de terceiros em um ISP;
    # ative apenas domínios específicos que a recursão local não resolve.
    local forward_addrs="${UNBOUND_FORWARD_ADDRS:-1.1.1.1 8.8.8.8}"
    local forward_lines="" addr dom
    for dom in $(normalizar_lista "${UNBOUND_FORWARD_DOMAINS:-}"); do
        if [[ ! "$dom" =~ ^[A-Za-z0-9._-]+$ ]]; then
            log "Domínio ignorado no forward-zone: ${dom}"
            continue
        fi
        dom="${dom%.}."
        forward_lines+="    forward-zone:"$'\n'
        forward_lines+="        name: \"${dom}\""$'\n'
        for addr in $forward_addrs; do
            if [[ "$addr" =~ ^[0-9A-Fa-f:.]+(@[0-9]+)?$ ]]; then
                forward_lines+="        forward-addr: ${addr}"$'\n'
            else
                log "Endereço de forward ignorado: ${addr}"
            fi
        done
        forward_lines+="        forward-first: yes"$'\n'$'\n'
    done

    write_unbound_fragment "85-forward.conf" << EOF
# Gerenciado por ${SCRIPT_NAME} — não edite manualmente
# 85-forward.conf — encaminhamento condicional (DESATIVADO por padrão)
#
# Política de DNS Recursivo de ISP (wiki BPF / GTER51): nunca use DNS de
# terceiros para toda a recursão. As consultas seguem pela raiz (Hyperlocal).
#
# Para encaminhar somente domínios que a resolução local não atende, defina
# UNBOUND_FORWARD_DOMAINS (ex.: "intranet.exemplo.local") antes de rodar.
# Resolvedores do forward: ${forward_addrs} (UNBOUND_FORWARD_ADDRS).
#
# Encaminhamento TOTAL (NÃO RECOMENDADO) — mantido desativado/comentado:
# forward-zone:
#     name: "."
#     forward-addr: 1.1.1.1
#     forward-addr: 8.8.8.8
#     forward-first: yes

${forward_lines}
EOF

    if [[ -n "$forward_lines" ]]; then
        log "Forward condicional ativo para: $(normalizar_lista "${UNBOUND_FORWARD_DOMAINS}") -> ${forward_addrs}"
        avisar_terminal "Forward condicional ativo: $(normalizar_lista "${UNBOUND_FORWARD_DOMAINS}") -> ${forward_addrs}"
    else
        log "Forward para 1.1.1.1/8.8.8.8 desativado (recursão local + DNSSEC)"
    fi

    write_unbound_fragment "90-auth-zone-root.conf" << EOF
# Gerenciado por ${SCRIPT_NAME} — não edite manualmente
# 90-auth-zone-root.conf — zona autoritativa da raiz (AXFR/IXFR)
auth-zone:
    name: "."
    master: "b.root-servers.net"
    master: "c.root-servers.net"
    master: "d.root-servers.net"
    master: "f.root-servers.net"
    master: "g.root-servers.net"
    master: "k.root-servers.net"
    master: "lax.xfr.dns.icann.org"
    master: "iad.xfr.dns.icann.org"
    fallback-enabled: yes
    for-downstream: no
    for-upstream: yes
    zonefile: "/var/lib/unbound/root.zone"
EOF

    write_unbound_fragment "95-auth-zone-arpa.conf" << EOF
# Gerenciado por ${SCRIPT_NAME} — não edite manualmente
# 95-auth-zone-arpa.conf — zona autoritativa de arpa. (AXFR/IXFR)
auth-zone:
    name: "arpa."
    master: "lax.xfr.dns.icann.org"
    master: "iad.xfr.dns.icann.org"
    fallback-enabled: yes
    for-downstream: no
    for-upstream: yes
    zonefile: "/var/lib/unbound/arpa.zone"
EOF

    log "Fragmentos do Unbound gravados em ${UNBOUND_CONF_DIR}"
}

# -------------------------
# Etapa 6 - resolv.conf
# -------------------------
configure_resolv() {
    backup_file "/etc/resolv.conf"
    rm -f /etc/resolv.conf

    {
        echo "# Gerenciado por ${SCRIPT_NAME}"
        echo "nameserver 127.0.0.1"
        if $HAS_IPV6; then echo "nameserver ::1"; fi
        echo "options edns0 trust-ad"
    } > /etc/resolv.conf

    if [[ -f /etc/dhcp/dhclient.conf ]]; then
        if ! grep -q "supersede domain-name-servers" /etc/dhcp/dhclient.conf; then
            echo 'supersede domain-name-servers 127.0.0.1;' >> /etc/dhcp/dhclient.conf
        fi
    fi
    log "/etc/resolv.conf ajustado para 127.0.0.1"
}

# -------------------------
# Etapa 7 - BGP / FRR
# -------------------------
configure_bgp() {
    if [[ -z "$ASN" ]]; then
        log "ASN não informado — configuração BGP ignorada"
        return 0
    fi

    backup_file "/etc/frr/frr.conf"
    backup_file "/etc/frr/daemons"

    local rpki_bloco tmp_frr
    rpki_bloco="$(mktemp)"
    extrair_bloco_rpki /etc/frr/frr.conf > "$rpki_bloco"

    sed -i 's/^bgpd=no$/bgpd=yes/' /etc/frr/daemons
    if ! grep -q "^vtysh_enable=yes" /etc/frr/daemons; then
        sed -i 's/^vtysh_enable=no$/vtysh_enable=yes/' /etc/frr/daemons \
            || echo "vtysh_enable=yes" >> /etc/frr/daemons
    fi

    tmp_frr="$(mktemp)"
    local v6_neighbor="" v6_af="" v6_prefix_lists=""
    if $HAS_IPV6; then
        v6_neighbor=" neighbor ${ipv6_gateway} remote-as ${ASN}
 neighbor ${ipv6_gateway} description IBGP-V6
 !"
        v6_af="
 !
 address-family ipv6 unicast
  redistribute kernel
  redistribute connected
  redistribute static
  neighbor ${ipv6_gateway} activate
  neighbor ${ipv6_gateway} prefix-list IBGP-V6-IN in
  neighbor ${ipv6_gateway} prefix-list IBGP-V6-OUT out
 exit-address-family"
        v6_prefix_lists="
!
ipv6 prefix-list IBGP-V6-IN seq 10 deny any
ipv6 prefix-list IBGP-V6-OUT seq 10 permit ${DNS_LO_IPV6_1}/128 le 128
ipv6 prefix-list IBGP-V6-OUT seq 20 permit ${DNS_LO_IPV6_2}/128 le 128
ipv6 prefix-list IBGP-V6-OUT seq 999 deny any"
    fi

    cat > "$tmp_frr" << FRRCONF
!
! Gerado por ${SCRIPT_NAME} v${VERSION} — ASN ${ASN}
!
router bgp ${ASN}
 bgp router-id ${ipv4_address}
 no bgp ebgp-requires-policy
 neighbor ${ipv4_gateway} remote-as ${ASN}
 neighbor ${ipv4_gateway} description IBGP-V4
 !
${v6_neighbor}
 address-family ipv4 unicast
  redistribute kernel
  redistribute connected
  redistribute static
  neighbor ${ipv4_gateway} prefix-list IBGP-V4-IN in
  neighbor ${ipv4_gateway} prefix-list IBGP-V4-OUT out
 exit-address-family${v6_af}
exit
!
ip prefix-list IBGP-V4-IN seq 10 deny any
ip prefix-list IBGP-V4-OUT seq 10 permit ${DNS_LO_IPV4_1}/32 le 32
ip prefix-list IBGP-V4-OUT seq 20 permit ${DNS_LO_IPV4_2}/32 le 32
ip prefix-list IBGP-V4-OUT seq 999 deny any${v6_prefix_lists}
!
end
FRRCONF

    if [[ -s "$rpki_bloco" ]]; then
        local tmp_com_rpki
        tmp_com_rpki="$(mktemp)"
        awk -v blk="$rpki_bloco" '
            { linhas[++n] = $0 }
            END {
                ultimo = 0
                for (i = 1; i <= n; i++) if (linhas[i] == "end") ultimo = i
                if (ultimo == 0) ultimo = n + 1
                for (i = 1; i < ultimo; i++) print linhas[i]
                while ((getline linha < blk) > 0) print linha
                close(blk)
                for (i = ultimo; i <= n; i++) print linhas[i]
            }
        ' "$tmp_frr" > "$tmp_com_rpki"
        mv "$tmp_com_rpki" "$tmp_frr"
        log "Bloco RPKI/ROV existente preservado no frr.conf"
    fi

    cp "$tmp_frr" /etc/frr/frr.conf
    chown frr:frr /etc/frr/frr.conf
    chmod 640 /etc/frr/frr.conf
    rm -f "$tmp_frr" "$rpki_bloco"
    log "frr.conf gravado para ASN ${ASN}"
}

# -------------------------
# Etapas 8 e 9 - Validação
# -------------------------
validar_e_reiniciar() {
    local conflict=""
    if command -v ss >/dev/null 2>&1; then
        conflict="$(ss -lntup 2>/dev/null | awk '$4 ~ /:53$/ {print $6}')" || true
        if [[ -n "$conflict" ]]; then
            log "Aviso: porta 53 em uso por ${conflict}"
        fi
    fi

    if ! unbound-checkconf >>"$LOG_FILE" 2>&1; then
        die "unbound-checkconf reprovou a configuração. O serviço NÃO foi reiniciado."
    fi
    log "unbound-checkconf OK"

    systemctl enable unbound.service >>"$LOG_FILE" 2>&1 || true
    run_step "Reiniciando Unbound..." systemctl restart unbound

    if [[ -n "$ASN" ]]; then
        run_step "Reiniciando FRR..." systemctl restart frr.service
        run_step "Habilitando FRR no boot..." systemctl enable frr.service
    fi
    log_ok "Serviços aplicados"
}

verificacao_final() {
    local svc status pid all_ok=true
    local services=(unbound)
    [[ -n "$ASN" ]] && services+=(frr)

    for svc in "${services[@]}"; do
        status="$(systemctl is-active "$svc" 2>/dev/null || echo inativo)"
        pid="$(systemctl show "$svc" --property=MainPID --value 2>/dev/null || echo -)"
        log "Serviço ${svc}: ${status} (PID ${pid})"
        [[ "$status" == "active" ]] || all_ok=false
        if command -v gum >/dev/null 2>&1; then
            if [[ "$status" == "active" ]]; then
                printf "  %s  %-18s %s\n" "$(gum style --foreground 46 "✓")" "$svc" "$(gum style --foreground 245 "active (${pid})")"
            else
                printf "  %s  %-18s %s\n" "$(gum style --foreground 196 "✗")" "$svc" "$(gum style --foreground 245 "${status}")"
            fi
        else
            if [[ "$status" == "active" ]]; then
                echo -e "  ${GREEN}✓${NC} ${svc}: ${status} (${pid})"
            else
                echo -e "  ${RED}✗${NC} ${svc}: ${status}"
            fi
        fi
    done

    if command -v dig >/dev/null 2>&1; then
        local ans
        if ans="$(dig +short +time=3 @127.0.0.1 google.com A 2>>"$LOG_FILE" | head -n 1)"; then
            if [[ -n "$ans" ]]; then
                log "dig @127.0.0.1 google.com A -> ${ans}"
                log_ok "DNS recursivo respondendo (${ans})"
            else
                avisar_terminal "DNS sem resposta para google.com (aguarde ou verifique root hints/firewall)."
                log "Aviso: dig retornou vazio"
            fi
        else
            avisar_terminal "Teste dig não concluído (veja ${LOG_FILE})."
            log "Aviso: dig falhou"
        fi
    fi

    $all_ok || log_error "Algum serviço está inativo: journalctl -xe --no-pager | tail -50"
}

# -------------------------
# Execução
# -------------------------
main() {
    local start_time executed_by

    if [[ "${EUID}" -ne 0 ]]; then
        echo "Este módulo deve ser executado como root." >&2
        exit 1
    fi

    touch "$LOG_FILE" 2>/dev/null || die "Não foi possível criar ${LOG_FILE}"
    chmod 640 "$LOG_FILE" 2>/dev/null || true
    init_backup

    start_time="$(date '+%Y-%m-%d %H:%M:%S')"
    executed_by="root (UID ${EUID})"
    if [[ -n "${SUDO_USER:-}" ]]; then
        executed_by="root (via sudo de ${SUDO_USER})"
    fi

    {
        echo "==============================================================================="
        echo " Setup_Server :: ${SCRIPT_NAME} v${VERSION}"
        echo " Iniciado em  : ${start_time}"
        echo " Executado por: ${executed_by}"
        echo " Backups      : ${BACKUP_DIR}"
        echo " Log          : ${LOG_FILE}"
        echo "==============================================================================="
    } >>"$LOG_FILE"

    if command -v gum >/dev/null 2>&1; then
        local banner
        banner="$(printf "%s\n%s" \
            "$(gum style --foreground 39 --bold "🌐  DNS Recursivo  •  Unbound + BGP")" \
            "$(gum style --foreground 245 "Debian 13 Trixie  •  resolução, ACLs do ASN e FRR")")"

        gum style \
            --border rounded \
            --border-foreground 39 \
            --padding "0 2" \
            --margin "0 1" \
            "$banner"
    fi

    step "Instalando Unbound, FRR e dependências"
    run_step "Instalando pacotes..." step_packages

    step "Detectando rede e parâmetros do servidor"
    collect_network_info

    step "Coletando ASN e blocos IPv4/IPv6 do provedor"
    collect_asn

    step "Configurando loopbacks, kernel e limites do sistema"
    configure_loopbacks
    configure_kernel
    configure_systemd_tuning
    configure_thp

    step "Gerando fragmentos do Unbound"
    configure_unbound

    step "Ajustando /etc/resolv.conf"
    configure_resolv

    step "Configurando BGP (FRR)"
    configure_bgp

    step "Validando e reiniciando serviços"
    validar_e_reiniciar

    step "Verificação final de serviços e DNS"
    verificacao_final

    log_ok "DNS Recursivo concluído em $(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [%s] [FIM] DNS Recursivo concluído com sucesso\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$LOG_TAG" >>"$LOG_FILE"

    echo
    avisar_terminal "Fragmentos: ${UNBOUND_CONF_DIR}"
    avisar_terminal "Backups: ${BACKUP_DIR}"
    avisar_terminal "Log detalhado: ${LOG_FILE}"
    echo
}

main "$@"
