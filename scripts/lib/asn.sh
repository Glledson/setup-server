#!/usr/bin/env bash
# ============================================================
# Setup_Server — biblioteca de ASN, CIDR e busca de blocos
# Consumida por scripts/services/unbound.sh e scripts/services/dns-reverso.sh.
# Requer scripts/lib/common.sh (log, LOG_FILE).
# ============================================================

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
# Consulta de blocos do ASN
# -------------------------
# Consulta RDAP do registro.br (/autnum/<ASN>) e extrai os blocos dos links
# "related" (/ip/<CIDR>); também captura o nome do titular (registrant).
# Se o RDAP não retornar blocos, tenta RIPEstat e depois whois RADB.
# Resultado: UNBOUND_ASN_PREFIXES (também em ASN_PREFIXES) e ASN_ORG.
consultar_blocos_asn() {
    local asn="$1" numero tmp="" raw="" nome="" prefix="" out="" fonte=""
    numero="${asn#AS}"
    UNBOUND_ASN_PREFIXES=""
    ASN_PREFIXES=""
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
    ASN_PREFIXES="$out"
    [[ -n "$fonte" ]] && log "Fonte dos blocos de ${asn}: ${fonte}"
}
