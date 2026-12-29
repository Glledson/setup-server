#!/usr/bin/env bash
# ============================================================
# Setup_Server - Módulo Bind9 DNS Reverso (Zonas in-addr.arpa/ip6.arpa)
# Chamado por: scripts/services/unbound.sh -> main()
# Baseado nas decisões do workshop: Bind9 em loopback 10.10.12.12:53,
# integração com Unbound via encaminhamento condicional de zonas
# reversas dos blocos do ASN (RDAP registro.br).
# ============================================================

# Bibliotecas compartilhadas (log/UI e ASN/RDAP)
LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../lib" && pwd)"
COMMON_LIB="${LIB_DIR}/common.sh"
ASN_LIB="${LIB_DIR}/asn.sh"
for lib in "$COMMON_LIB" "$ASN_LIB"; do
    [[ -f "$lib" ]] || { echo "Biblioteca não encontrada: ${lib}" >&2; exit 1; }
done
# shellcheck source=/dev/null
. "$COMMON_LIB"
# shellcheck source=/dev/null
. "$ASN_LIB"

SCRIPT_NAME="scripts/services/bind9.sh"
RUN_TS="$(date '+%Y%m%d_%H%M%S')"
BACKUP_DIR="/var/backups/setup-server/dns-reverso_${RUN_TS}"

# -------------------------
# Configurações fixas do Bind9
# -------------------------
# Loopback dedicado para Bind9 não conflitar com o Unbound (10.10.10.x / 10.10.11.x)
BIND9_LO_IPV4="10.10.12.12"
BIND9_CONF_DIR="/etc/bind"
BIND9_ZONE_DIR="/var/lib/bind"
BIND9_LOG_FILE="/var/log/bind/bind.log"
BLOCKLIST_FILE="/etc/unbound/bloqueio.conf"

# -------------------------
# Etapa 1 - Instala Bind9 e utilitários
# -------------------------
step_packages() {
    local pacote
    local pacotes=(
        bind9 bind9-doc bind9utils python3 curl wget jq whois
        ca-certificates gnupg rsync iproute2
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
# Etapa 2 - Configura loopback dedicado para Bind9
# -------------------------
configure_bind9_loopback() {
    local loopback_conf="/etc/network/interfaces.d/loopback-bind9.conf"
    mkdir -p /etc/network/interfaces.d

    backup_file "$loopback_conf"

    cat > "$loopback_conf" << EOF
# Loopback dedicado para Bind9 (não conflita com o Unbound)
auto lo:bind9
iface lo:bind9 inet static
    address ${BIND9_LO_IPV4}/32
EOF

    run_step_soft "Subindo lo:bind9..." ifup lo:bind9 || true
    avisar_terminal "Loopback Bind9 configurado: ${BIND9_LO_IPV4}/32"
}

# -------------------------
# Etapa 3 - Consulta de blocos do ASN (via lib asn.sh)
# -------------------------
collect_asn_blocks() {
    # Usa a função consultar_blocos_asn já definida em scripts/lib/asn.sh
    # que preenche: UNBOUND_ASN_PREFIXES, ASN_PREFIXES, ASN_ORG, Fonte
    if [[ -z "$UNBOUND_ASN" || "$UNBOUND_ASN" == "0" || "$UNBOUND_ASN" == "none" ]]; then
        log "Nenhum ASN informado — Bind9 gerará apenas zonas de loopback 127.0.0.1/24."
        return 0
    fi

    consultar_blocos_asn "$UNBOUND_ASN"

    if [[ -n "$UNBOUND_ASN_PREFIXES" ]]; then
        log "Blocos do ASN ${UNBOUND_ASN} (${ASN_ORG:+${ASN_ORG}}) encontrados: ${UNBOUND_ASN_PREFIXES}"
    else
        log "Nenhum bloco encontrado para ASN ${UNBOUND_ASN} (consultado RDAP/RIPEstat/RADB)."
    fi
}

# -------------------------
# Etapa 4 - Gera zonas reversas do Bind9 a partir dos blocos do ASN
# -------------------------
generate_reverse_zones() {
    local tmp_zone="/tmp/bind9-reverse-${RUN_TS}.txt"
    local -a ipv4_blocks=() ipv6_blocks=()
    local prefix org_asn
    org_asn="${ASN_ORG:-Provedor}"

    # Zona de loopback 127.0.0.1
    echo "\$TTL 3600" > "$tmp_zone"
    echo "@   IN   SOA   ns1.example.com. admin.example.com. (" >> "$tmp_zone"
    echo "            2024010101  3600  1800  604800  86400" >> "$tmp_zone"
    echo ")   IN   NS   ns1.example.com." >> "$tmp_zone"
    echo; echo "\$TTL 3600" >> "$tmp_zone"
    echo "@   IN   NS   ns1.example.com." >> "$tmp_zone"
    echo; echo "${BIND9_LO_IPV4}   IN   PTR   servidor.local." >> "$tmp_zone"

    # Zonas a partir dos blocos IPv4 do ASN
    for prefix in $UNBOUND_ASN_PREFIXES; do
        # Só processa IPv4 (contém apenas dígitos e um slash)
        if [[ "$prefix" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/[0-9]+$ ]]; then
            local cidr="${prefix##*/}"
            local network="${prefix%/*}"
            local rev_net
            rev_net="$(python3 -c "
import ipaddress
net = ipaddress.IPv4Network('${network}/${cidr}', strict=False)
print(str(net.reverse_pointer))" 2>/dev/null)" || continue

            # Gera SOA/NS básico por bloco (exemplo genérico)
            echo; echo "\$TTL 3600" >> "$tmp_zone"
            echo "\$ORIGIN ${rev_net}." >> "$tmp_zone"
            echo "@   IN   SOA   ns1.${org_asn// /_}. example.com. admin.example.com. (" >> "$tmp_zone"
            echo "            2024010101  3600  1800  604800  86400" >> "$tmp_zone"
            echo ")   IN   NS   ns1.${org_asn// /_}." >> "$tmp_zone"
            echo; echo "\$ORIGIN ${rev_net}." >> "$tmp_zone"
            echo "@   IN   NS   ns1.${org_asn// /_}."
            echo; echo "   IN   PTR   servidor-${org_asn}.${rev_net}."
        fi
    done

    # IPv6 se houver prefixos
    if [[ "$HAS_IPV6" == "true" && -n "$IPV6_PREFIX" ]]; then
        for prefix in $IPV6_PREFIX; do
            if [[ "$prefix" =~ ^[0-9a-fA-F:]+/[0-9]+$ ]]; then
                echo; echo "\$TTL 3600" >> "$tmp_zone"
                echo "\$ORIGIN ${prefix}." >> "$tmp_zone"
                echo "@   IN   SOA   ns1.${org_asn// /_}. example.com. admin.example.com. (" >> "$tmp_zone"
                echo "            2024010101  3600  1800  604800  86400" >> "$tmp_zone"
                echo ")   IN   NS   ns1.${org_asn// /_}." >> "$tmp_zone"
                echo; echo "\$ORIGIN ${prefix}." >> "$tmp_zone"
                echo "@   IN   NS   ns1.${org_asn// /_}."
            fi
        done
    fi

    # Arquivo editável pelo técnico (apresentado ao final)
    echo; echo "# --- Arquivo de PTRs editáveis pelo técnico ---" >> "$tmp_zone"
    echo "# Edite /etc/bind/${org_asn// /_}-rev-ptr.conf e reexecute o módulo" >> "$tmp_zone"
    echo "# ou use: nsupdate com TSIG para atualizações dinâmicas." >> "$tmp_zone"

    # Copia para o diretório do Bind9
    mkdir -p "$BIND9_ZONE_DIR"
    cp -f "$tmp_zone" "${BIND9_ZONE_DIR}/${org_asn// /_}-reverso.zone"
    log "Zona reversa gerada: ${BIND9_ZONE_DIR}/${org_asn// /_}-reverso.zone"
    avisar_terminal "Zona reversa disponível em: ${BIND9_ZONE_DIR}/${org_asn// /_}-reverso.zone"

    rm -f "$tmp_zone"
}

# -------------------------
# Etapa 5 - Configura o named.conf para o Bind9
# -------------------------
configure_bind9_named() {
    local named_conf="${BIND9_CONF_DIR}/named.conf.local"

    backup_file "$named_conf"

    # Bloco zone para a reversa do ASN (se houver blocos)
    local zone_block=""
    if [[ -n "$UNBOUND_ASN_PREFIXES" ]]; then
        zone_block="
zone \"${org_asn// /_}\" {
    type master;
    file \"${BIND9_ZONE_DIR}/${org_asn// /_}-reverso.zone\";
    allow-update { none; };
    allow-transfer { none; };
};
"
    fi

    # Bloco zone para loopback 127.0.0.1 (sempre)
    local loopback_zone="
zone \"127.0.0.1\" {
    type master;
    file \"${BIND9_ZONE_DIR}/127.0.0.1.rev\";
    allow-update { none; };
    allow-transfer { none; };
};
"

    # Zona IPv6 loopback (se HAS_IPV6)
    local ipv6_zone=""
    if [[ "$HAS_IPV6" == "true" ]]; then
        ipv6_zone="
zone \"127.in-addr.arpa\" {
    type master;
    file \"${BIND9_ZONE_DIR}/127.0.0.1.rev\";
    allow-update { none; };
    allow-transfer { none; };
};
"
    fi

    mkdir -p "$BIND9_ZONE_DIR"

    # Cria o arquivo 127.0.0.1.rev padrão se não existir
    if [[ ! -f "${BIND9_ZONE_DIR}/127.0.0.1.rev" ]]; then
        cat > "${BIND9_ZONE_DIR}/127.0.0.1.rev" << EOF
\$TTL 3600
@   IN   SOA   ns1.example.com. admin.example.com. (
            2024010101  3600  1800  604800  86400
)
        IN   NS   ns1.example.com.
EOF
    fi

    cat > "$named_conf" << EOF
// -------------------------
// named.conf.local — gerado por ${SCRIPT_NAME} v${PROJECT_VERSION}
// -------------------------
${loopback_zone}
${ipv6_zone}
${zone_block}
// Endereço do loopback dedicado para Bind9 (sem conflitar com o Unbound)
server {
    listen ${BIND9_LO_IPV4} port 53;
}
// Configurações globais
options {
    directory "${BIND9_ZONE_DIR}";
    pid-file "/run/bind.pid";
    listen-on { ${BIND9_LO_IPV4}; };
    listen-on-v6 { none };
    recursion no;          # Bind9 autoritativo — não faz recursão para clientes
    dnssec-validation auto;
    allow-query { any; };
    version "Bind9-Setup-Server";
};
EOF

    log "Configuração do Bind9 escrita: ${named_conf}"
    avisar_terminal "Bind9 escutando em ${BIND9_LO_IPV4}:53"
}

# -------------------------
# Etapa 6 - Valida e reinicia o Bind9
# -------------------------
validate_and_restart_bind9() {
    log "Validando configuração do Bind9..."
    if command -v named-checkconf >/dev/null 2>&1; then
        named-checkconf || {
            log_warn "named-checkconf encontrou avisos/erros na configuração do Bind9."
            avisar_terminal "Revisar ${LOG_FILE} e /etc/bind/named.conf.local"
            return 1
        }
        log "named-checkconf: OK"
    else
        log "named-checkconf não encontrado — pulando validação automática."
    fi

    if command -v named-checkzone >/dev/null 2>&1; then
        if [[ -f "${BIND9_ZONE_DIR}/${org_asn// /_}-reverso.zone" ]]; then
            named-checkzone "${org_asn// /_}" "${BIND9_ZONE_DIR}/${org_asn// /_}-reverso.zone" || {
                log_warn "named-checkzone encontrou problemas na zona reversa do ASN."
            } || true
            log "named-checkzone: zona reversa do ASN verificada"
        fi
    fi

    # Reinicia o Bind9 (systemd)
    if systemctl is-active --quiet bind9 2>/dev/null; then
        systemctl restart bind9 || {
            log_error "Falha ao reiniciar o Bind9."
            avisar_terminal "Falha no restart do Bind9 — veja ${LOG_FILE}"
            return 1
        }
        log "Bind9 reiniciado com sucesso."
        avisar_terminal "Bind9 ativo em ${BIND9_LO_IPV4}:53"
    else
        log "Bind9 não estava ativo — iniciando..."
        systemctl enable --now bind9 || {
            log_error "Falha ao habilitar/iniciar o Bind9."
            return 1
        }
        log "Bind9 habilitado e iniciado."
    fi
}

# -------------------------
# Etapa 7 - Integração com Unbound (encaminhamento condicional)
# -------------------------
configure_unbound_forward_reverse() {
    # Faz o Unbound encaminhar apenas as zonas reversas do ASN para o Bind9
    # e não para 1.1.1.1/8.8.8.8 (já estão comentados pelo padrão v0.2.0)

    local forward_conf="${UNBOUND_CONF_DIR}/85-forward.conf"

    if [[ -n "$UNBOUND_ASN_PREFIXES" ]]; then
        # Cria forward-first para os blocos do ASN apenas
        printf 'forward-zone:\n    name: "%s"\n    forward-first: yes\n    forward-address: %s port 53\n' \
            "${org_asn// /_}" "${BIND9_LO_IPV4}" >> "$forward_conf"
        log "Forward configurado para zona reversa do ASN -> Bind9 em ${BIND9_LO_IPV4}:53"
    else
        log "Nenhum bloco ASN — forward para Bind9 não configurado."
    fi
}

# -------------------------
# Main do módulo bind9
# -------------------------
main() {
    export -f log log_ok log_warn log_error erro_ui avisar_terminal die
    export -f step_packages configure_bind9_loopback collect_asn_blocks
    export -f generate_reverse_zones configure_bind9_named validate_and_restart_bind9
    export -f configure_unbound_forward_reverse

    # Exporta also as variáveis usadas nas funções exportadas
    export UNBOUND_ASN_PREFIXES ASN_ORG HAS_IPV6 IPV6_PREFIX

    STEP_TOTAL=7
    STEP_CURRENT=0

    step "Iniciando módulo DNS Reverso (Bind9)"

    # 1. Pacotes
    step "1/7 — Instalando pacotes do Bind9"
    step_packages

    # 2. Loopback dedicado
    step "2/7 — Configurando loopback dedicado para Bind9"
    configure_bind9_loopback

    # 3. Blocos ASN
    step "3/7 — Consultando blocos do ASN ${UNBOUND_ASN:-none} via RDAP/RIPEstat/RADB"
    collect_asn_blocks

    # 4. Zonas reversas
    step "4/7 — Gerando zonas reversas do Bind9 a partir dos blocos do ASN"
    generate_reverse_zones

    # 5. named.conf
    step "5/7 — Configurando named.conf do Bind9"
    configure_bind9_named

    # 6. Valida e reinicia
    step "6/7 — Validando e reiniciando o Bind9"
    validate_and_restart_bind9

    # 7. Forward para Bind9 no Unbound
    step "7/7 — Integrando forward condicional ao Unbound"
    configure_unbound_forward_reverse

    log_ok "Módulo DNS Reverso (Bind9) concluído em $(date '+%Y-%m-%d %H:%M:%S')"
    printf '[%s] [%s] [FIM] DNS Reverso (Bind9) concluído com sucesso\n' \
        "$(date '+%Y-%m-%d %H:%M:%S')" "$LOG_TAG" >>"$LOG_FILE"
    avisar_terminal "Fragmentos: ${UNBOUND_CONF_DIR}"
    avisar_terminal "Backups: ${BACKUP_DIR}"
    avisar_terminal "Log detalhado: ${LOG_FILE}"
    echo
}
main "$@"