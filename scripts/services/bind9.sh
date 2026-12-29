#!/usr/bin/env bash
# ============================================================
# Setup_Server - Módulo Bind9 DNS Reverso (v0.4.0)
# Autor: Gledsom Oliveira
# Plataforma: Debian 13 (Trixie)
# ============================================================

set -Eeuo pipefail

LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../lib" && pwd)"
. "${LIB_DIR}/common.sh"

SCRIPT_NAME="scripts/services/bind9.sh"
REV_DIR="/var/cache/bind/rev"
REV_IPV4_DIR="${REV_DIR}/ipv4"
REV_IPV6_DIR="${REV_DIR}/ipv6"

NAMED_CONF_LOCAL="/etc/bind/named.conf.local"
NAMED_CONF_REV="/etc/bind/named.conf.d/setup-server-reverse.conf"
BACKUP_DIR="/var/backups/setup-server/bind9"

validar_dominio() {
    local dominio="${1,,}"
    [[ "$dominio" =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]
}

gerar_serial() {
    local serial="$(date +%Y%m%d)00"
    local anterior=""
    [[ -f "${BACKUP_DIR}/serial" ]] && read -r anterior < "${BACKUP_DIR}/serial" || true
    [[ "$anterior" =~ ^[0-9]{10}$ ]] && (( 10#$anterior >= 10#$serial )) && serial=$((10#$anterior + 1))
    printf '%s\n' "$serial"
}

backup_configuracao() {
    mkdir -p "$BACKUP_DIR"
    local backup_data="$(date +%Y%m%d_%H%M%S)"
    [[ -d /etc/bind ]] && tar -czf "${BACKUP_DIR}/bind9_${backup_data}.tar.gz" -C /etc bind
    log_ok "Backup realizado em ${BACKUP_DIR}"
}

step_packages() {
    local pacotes=("bind9" "bind9-dnsutils" "ipv6calc" "whois" "rsync" "python3")
    apt-get update -y && apt-get install -y "${pacotes[@]}"
    command -v named-checkconf >/dev/null
    systemctl enable bind9
}

detectar_ipv4() { ip -o -4 addr show scope global | awk '$4 ~ /\/24$/ {print $4; exit}'; }
detectar_ipv6() { ip -o -6 addr show scope global | awk '$4 !~ /^fe80:/ {print $4; exit}'; }

gerar_zonas_ipv4() {
    local endereco="$(detectar_ipv4)"
    [[ -z "$endereco" ]] && { log_warn "Nenhum IPv4 /24 encontrado."; return 0; }
    local ip_addr="${endereco%/*}"; IFS='.' read -r -a octetos <<< "$ip_addr"
    local a="${octetos[0]}" b="${octetos[1]}" c="${octetos[2]}"
    local reverse_zone="${c}.${b}.${a}.in-addr.arpa"
    local destino="${REV_IPV4_DIR}/${a}.${b}.${c}.rev"
    mkdir -p "$REV_IPV4_DIR"
    local tmp="$(mktemp)"; cat <<EOF > "$tmp"
\$ORIGIN ${reverse_zone}.
\$TTL 86400
@ IN SOA ns1.${DOMAIN}. admin.${DOMAIN}. ( ${DATA_FORMATADA} 14400 3600 2419200 300 )
    NS ns1.${DOMAIN}.
    NS ns2.${DOMAIN}.
\$GENERATE 0-255 \$ PTR ${a}-${b}-${c}-\$\.${DOMAIN}.
EOF
    named-checkzone "$reverse_zone" "$tmp" && mv -f "$tmp" "$destino"
    printf 'zone "%s" {\n    type master;\n    file "%s";\n};\n' "$reverse_zone" "$destino" > "${REV_IPV4_DIR}/zone.conf"
}

gerar_zonas_ipv6() {
    local endereco="$(detectar_ipv6)"
    [[ -z "$endereco" ]] && { log_warn "Nenhum IPv6 global encontrado."; return 0; }
    local ip_addr="${endereco%/*}"; local prefixo="${endereco#*/}"
    (( prefixo % 4 != 0 )) && { log_warn "Prefixo IPv6 não alinhado em nibbles."; return 0; }
    local reverse_zone="$(python3 -c "import ipaddress; ip=ipaddress.IPv6Address('${ip_addr}'); print('.'.join(reversed(ip.exploded.replace(':', '')[:$prefixo//4])) + '.ip6.arpa')" )"
    mkdir -p "$REV_IPV6_DIR"; local destino="${REV_IPV6_DIR}/ipv6_rev.rev"
    local tmp="$(mktemp)"; cat <<EOF > "$tmp"
\$ORIGIN ${reverse_zone}.
\$TTL 3600
@ IN SOA ns1.${DOMAIN}. admin.${DOMAIN}. ( ${DATA_FORMATADA} 14400 3600 2419200 300 )
    NS ns1.${DOMAIN}.
EOF
    named-checkzone "$reverse_zone" "$tmp" && mv -f "$tmp" "$destino"
    printf 'zone "%s" {\n    type master;\n    file "%s";\n};\n' "$reverse_zone" "$destino" > "${REV_IPV6_DIR}/zone.conf"
}

finalizar_bind9() {
    mkdir -p /etc/bind/named.conf.d "$REV_DIR"
    local tmp="$(mktemp)"
    [[ -f "${REV_IPV4_DIR}/zone.conf" ]] && cat "${REV_IPV4_DIR}/zone.conf" >> "$tmp"
    [[ -f "${REV_IPV6_DIR}/zone.conf" ]] && cat "${REV_IPV6_DIR}/zone.conf" >> "$tmp"
    [[ ! -s "$tmp" ]] && { rm -f "$tmp"; die "Nenhuma zona gerada."; }
    install -o root -g bind -m 0640 "$tmp" "$NAMED_CONF_REV" && rm -f "$tmp"
    grep -Fq "$NAMED_CONF_REV" "$NAMED_CONF_LOCAL" || echo 'include "'"$NAMED_CONF_REV"'";' >> "$NAMED_CONF_LOCAL"
    chown -R bind:bind "$REV_DIR" && chmod 0750 "$REV_DIR"
    named-checkconf && systemctl restart bind9
}

# Exportação para subshells
export -f step_packages detectar_ipv4 detectar_ipv6 gerar_zonas_ipv4 gerar_zonas_ipv6 finalizar_bind9 backup_configuracao validar_dominio gerar_serial

# Main
require_root
STEP_TOTAL=6; STEP_CURRENT=0; export STEP_TOTAL STEP_CURRENT

DOMAIN="$(gum input --header "Configuração do DNS Reverso" --placeholder "Digite o domínio (ex: provedor.com.br)")"
[[ -z "$DOMAIN" ]] && die "Domínio vazio."
DOMAIN="${DOMAIN,,}"
validar_dominio "$DOMAIN" || die "Domínio inválido: ${DOMAIN}"
DATA_FORMATADA="$(gerar_serial)"; export DOMAIN DATA_FORMATADA REV_DIR REV_IPV4_DIR REV_IPV6_DIR NAMED_CONF_LOCAL NAMED_CONF_REV BACKUP_DIR

step "Instalando Bind9" && run_step "Instalando pacotes" step_packages
step "Realizando backup" && run_step "Backup configuração" backup_configuracao
step "Configurando Zonas IPv4" && run_step "Gerando zonas IPv4" gerar_zonas_ipv4
step "Configurando Zonas IPv6" && run_step "Gerando zonas IPv6" gerar_zonas_ipv6
step "Finalizando BIND9" && run_step "Publicando configuração" finalizar_bind9
mkdir -p "$BACKUP_DIR" && printf '%s\n' "$DATA_FORMATADA" > "${BACKUP_DIR}/serial"
log_ok "DNS Reverso configurado para ${DOMAIN}"