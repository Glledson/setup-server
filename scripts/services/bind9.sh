#!/usr/bin/env bash
# ============================================================
# Setup_Server - Módulo Bind9 DNS Reverso (v0.3.3)
# Baseado no script L8-rev-2026.sh de Gledsom Oliveira
# ============================================================

LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../lib" && pwd)"
. "${LIB_DIR}/common.sh"

SCRIPT_NAME="scripts/services/bind9.sh"
REV_DIR="/var/cache/bind/rev"
NAMED_CONF_LOCAL="/etc/bind/named.conf.local"
DATA_FORMATADA=$(date "+%Y%m%d%H")

# 1. Instalação de pacotes
step_packages() {
    local pacotes=("bind9" "bind9-dnsutils" "ipv6calc" "whois" "rsync")
    apt-get update -y >/dev/null 2>&1
    for pacote in "${pacotes[@]}"; do
        apt-get install -y "$pacote" >/dev/null 2>&1
    done
}

# 2. Configuração de Zonas IPv4 (4 zonas /24)
gerar_zonas_ipv4() {
    local ip_addr="$(hostname -I | awk '{print $1}')"
    [[ -z "$ip_addr" ]] && return 0
    
    IFS='.' read -r -a octetos <<< "$ip_addr"
    local a="${octetos[0]}" b="${octetos[1]}" c="${octetos[2]}"
    
    mkdir -p "$REV_DIR"
    echo "" > "$NAMED_CONF_LOCAL"

    for i in 0 1 2 3; do
        local valor_c=$((c + i))
        local reverse_zone="$valor_c.$b.$a.in-addr.arpa"
        local filename_path="$REV_DIR/$a.$b.$valor_c.rev"
        
        cat <<EOF > "$filename_path"
\$ORIGIN .
\$TTL 86400
$reverse_zone IN SOA ns1.$DOMAIN. admin.$DOMAIN. (
    $DATA_FORMATADA ; serial
    14400 ; refresh
    3600  ; retry
    2419200 ; expire
    300 ; minimum
)
    NS ns1.$DOMAIN.
    NS ns2.$DOMAIN.
\$ORIGIN $reverse_zone.
2 PTR ns1.$DOMAIN.
2 PTR ns2.$DOMAIN.
\$GENERATE 0-255 \$ PTR $a-$b-$valor_c-\$.$DOMAIN.
EOF
        echo "zone \"$reverse_zone\" { type master; file \"$filename_path\"; };" >> "$NAMED_CONF_LOCAL"
    done
}

# 3. Configuração de Zonas IPv6 (ipv6calc)
gerar_zonas_ipv6() {
    local ip6_addr="$(hostname -I | awk '{print $2}')"
    [[ -z "$ip6_addr" ]] && return 0
    
    local full_nibbles=$(ipv6calc -O revnibbles.arpa "$ip6_addr")
    local rev_zone_name=$(echo "$full_nibbles" | sed 's/\.ip6\.arpa\.//' | rev | cut -d'.' -f1-8 | rev).ip6.arpa
    local path="$REV_DIR/ipv6_rev.rev"

    cat <<EOF > "$path"
\$ORIGIN .
\$TTL 3600
$rev_zone_name IN SOA ns1.$DOMAIN. admin.$DOMAIN. (
    $DATA_FORMATADA ; serial
    14400 ; refresh
    3600  ; retry
    2419200 ; expire
    300 ; minimum
)
    NS ns1.$DOMAIN.
    NS ns2.$DOMAIN.
$full_nibbles. PTR ns1.$DOMAIN.
$full_nibbles. PTR ns2.$DOMAIN.
EOF
    echo "zone \"$rev_zone_name\" { type master; file \"$path\"; };" >> "$NAMED_CONF_LOCAL"
}

# Main
require_root
DOMAIN=$(gum input --placeholder "Digite o Domínio (ex: provedor.com.br)")
[[ -z "$DOMAIN" ]] && die "Domínio vazio."

step "Instalando Bind9 e dependências"
run_step "Instalando pacotes" step_packages

step "Configurando Zonas IPv4"
run_step "Gerando zonas IPv4" gerar_zonas_ipv4

step "Configurando Zonas IPv6"
run_step "Gerando zonas IPv6" gerar_zonas_ipv6

step "Finalizando e reiniciando BIND9"
run_step "Ajustando permissões e reiniciando" bash -c "chown -R bind:bind '$REV_DIR' && [ ! -L /etc/bind/master-rev ] && ln -s '$REV_DIR' /etc/bind/master-rev && named-checkconf && systemctl restart bind9"

log_ok "DNS Reverso configurado para $DOMAIN"
