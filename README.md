<div align="center">

# ⚡ Setup_Server

```text
    ╔══════════════════════════════════════════════════════════════════════╗
    ║  Automação e instalação de serviços para servidores Debian 13        ║
    ║  Feito para provedores de internet e técnicos de campo               ║
    ╚══════════════════════════════════════════════════════════════════════╝
```

> *Do servidor cru ao DNS recursivo — com um menu, sem adivinhação.*

![versão](https://img.shields.io/badge/vers%C3%A3o-v0.3.1-39?style=for-the-badge)
![Debian](https://img.shields.io/badge/Debian-13%20Trixie-A9543A?style=for-the-badge&logo=debian)
![Bash](https://img.shields.io/badge/Bash-5.x-4EAA25?style=for-the-badge&logo=gnu-bash)
![Unbound](https://img.shields.io/badge/Unbound-DNSSEC%20%2B%20Anycast-1F6FEB?style=for-the-badge)
![Licença](https://img.shields.io/badge/licen%C3%A7a-MIT-46C6BF?style=for-the-badge)

[Repositório](https://github.com/Glledson/setup-server) · [Começar](#comece) · [DNS Recursivo](#dns-recursivo) · [Variáveis](#variaveis) · [Onde está tudo](#onde-esta-tudo) · [Contato](#contato)

</div>

---

## O que é isso?

Um **painel interativo em Bash + `gum`** para padronizar a preparação e a instalação de serviços em servidores Debian 13 de ISPs. Em vez de copiar receitas de terminal, você executa um script mestre que valida o ambiente, sincroniza o repositório e apresenta módulos prontos — com log centralizado, backups e validação antes de reiniciar qualquer serviço.

> 🧭 **Filosofia:** tudo começa pelo ASN do provedor. Com o ASN em mãos, o script busca os blocos IPv4/IPv6 no **registro.br (RDAP)** e monta a ACL do DNS a partir da realidade da rede, não de um modelo genérico.

---

<a id="comece"></a>

## Comece em 3 linhas

```bash
git clone https://github.com/Glledson/setup-server.git /opt/setup-server
cd /opt/setup-server
./setup_install.sh
```

**Pré-requisitos:** root (`sudo` ou login direto), Debian 13 (Trixie) e acesso à internet. `sudo`, `gum`, `git` e `curl` são instalados automaticamente se faltarem.

### O que acontece antes do primeiro menu

1. **Portão de entrada** — verifica `root`, Debian 13 e instala as ferramentas ausentes (incluindo `gum` via repositório oficial da Charm).
2. **Sincronização** — `git pull --ff-only` em `/opt/setup-server`: o servidor sempre roda a versão mais recente do repositório.
3. **Cabeçalho de log** — abre `/var/log/setup.log` (`0640`) com versão, horário, executor e URL do repositório.
4. **Menu** — exibe o banner, os dados de contato e as categorias navegáveis.

---

## Mapa da navegação

```mermaid
flowchart TD
    A["./setup_install.sh"] --> B{"Root · Debian 13<br/>sudo · gum · git"}
    B -->|"instala o que faltar"| C["git pull --ff-only<br/>/opt/setup-server"]
    C --> D["☰ Menu principal"]
    D -->|"🛠️ PREPARAR"| E["sources · pacotes · banners · SSH"]
    D -->|"⚙️ SERVIÇOS"| F["🌐 DNS Recursivo (Unbound + BGP)"]
    D -->|"🧽 LIMPEZA"| G["🚧 em breve"]
    D -->|"🚪 SAIR"| H["Até logo!"]
    F --> I["ASN → RDAP registro.br"]
    I --> J["Autotuning por CPU/RAM"]
    J --> K["Fragmentos Unbound + FRR"]
    K --> L["unbound-checkconf → restart → dig"]
```

| Categoria | O que faz | Status |
| --- | --- | --- |
| 🛠️ **PREPARAR** | Sources Debian 13, pacotes, bash/aliases, banners, SSH e chave de root | ✅ Disponível |
| ⚙️ **SERVIÇOS → DNS Recursivo** | Unbound + FRR (BGP), ASN via RDAP, DNSSEC, ACLs e autotuning | ✅ Disponível |
| ⚙️ SERVIÇOS → Zabbix / NTP / FTP | — | 🚧 Em breve |
| 🧽 **LIMPEZA** | Remover temporários e limpar cache de pacotes | 🚧 Em breve |
| 🚪 **SAIR** | Encerra com mensagem de despedida | ✅ Disponível |

---

## 🛠️ PREPARAR

Dez etapas numeradas (`[n/10 | %]`), com progresso no terminal e detalhes no log:

1. Backup e reorganização dos repositórios Debian 13 (`trixie`)
2. Atualização dos índices de pacotes
3. Atualização de todos os pacotes instalados
4. Instalação dos pacotes essenciais
5. `bash-completion` global
6. `/root/.bashrc`: aliases, `grc`, `fzf` e `PS1`
7. Banner pré-login (`/etc/issue.net`, a partir de `config/issue.net`)
8. Banner pós-login (`/etc/profile.d/setup-banner.sh`)
9. Porta e configuração do SSH (`/etc/ssh/sshd_config`) com restart validado
10. Chave pública SSH para `root` (opcional)

---

<a id="dns-recursivo"></a>

## ⚙️ SERVIÇOS → DNS Recursivo

> **DNS Recursivo Anycast Hyperlocal** — sem encaminhamento para DNS de terceiros: a resolução segue pela raiz, com zonas autoritativas locais de `.` e `arpa.` via AXFR/IXFR. Referências: [wiki BPF](https://wiki.brasilpeeringforum.org/w/DNS_Recursivo_Anycast_Hyperlocal) e [GTER51](https://ftp.registro.br/pub/gter/gter51/08-DNS-recursivo-anycast.pdf).

### Fluxo em 9 etapas

| # | Etapa | Destaque |
| --- | --- | --- |
| 1 | Pacotes | `unbound`, `frr` (repos Debian), `dnsutils`, `jq`, `whois`… |
| 2 | Detecção + tuning | CPU, RAM, interface primária e perfil automático |
| 3 | ASN | Pergunta o ASN e consulta blocos via **RDAP `registro.br`** (fallback: RIPEstat / whois RADB) |
| 4 | Rede e kernel | Loopbacks DNS, sysctl/conntrack, `LimitNOFILE` e THP |
| 5 | Fragmentos | Gera `10-*.conf` … `95-*.conf` + `frr.conf` com backups |
| 6 | Resolv.conf | Aponta a resolução local para os loopbacks |
| 7 | BGP / FRR | Configura iBGP preservando bloco RPKI/ROV existente |
| 8 | Validação | `unbound-checkconf` **antes** de reiniciar `unbound` e `frr` |
| 9 | Verificação | `systemctl is-active` + `dig @127.0.0.1 google.com A` |

### Autotuning por hardware

O perfil é calculado a partir de CPUs e RAM — nenhuma edição manual de `unbound.conf` necessária:

| Perfil | Critério (aprox.) | O que é ajustado |
| --- | --- | --- |
| `compacto` | 1–2 CPUs / ≤ 2 GB | threads = CPUs, slabs potência de 2 ≥ threads |
| `medio` | 4 CPUs / 4 GB | `rrset = 2 × msg`, `outgoing-range = 2 × num-queries-per-thread` |
| `robusto` | 6–8 CPUs / ≥ 16 GB | `so-reuseport`, `serve-expired`, buffers 4m, `LimitNOFILE` |
| `alto-desempenho` | 24+ CPUs / 64+ GB | caches limitadas a ~25% da RAM, `LimitNOFILE` elevado |

Exemplo real (6 CPUs / 24 GB): `num-threads: 6` · `msg-cache: 512m` · `rrset-cache: 1024m` · `outgoing-range: 8192` · `num-queries-per-thread: 4096` · `LimitNOFILE=131072`.

### Segurança e política DNS

- **ACLs comentadas e auditáveis** — blocos delimitados no `20-acl.conf`:
  - loopbacks e rede primária (`# Loopback...`, `# Rede primária (eth0)`)
  - RFC 1918 e CGNAT RFC 6598 (`# [RFC1918] ...`, `# [RFC6598] ...`), liberadas por padrão
  - blocos do ASN com titular (`# [AS267429] GRAFNET TELECOM`), vindos do RDAP
  - exceções via `UNBOUND_ACCESS` e `0.0.0.0/0 refuse` + `::/0 refuse` explícitos
- **DNSSEC habilitado** — `module-config: "respip validator iterator"`, `harden-*`, `aggressive-nsec` e trust anchor da raiz.
- **Endurecimento** — `unwanted-reply-threshold: 1000000`, `deny-any: yes`, `ratelimit` por zona (`UNBOUND_RATELIMIT`, padrão `1000`), `ip-ratelimit` desativado por padrão para não penalizar CGNAT (`UNBOUND_IP_RATELIMIT`), `cache-min-ttl: 10`, `include` da blocklist entre aspas.
- **Forward condicional desativado** — `1.1.1.1` / `8.8.8.8` ficam comentados; para domínios específicos que a recursão local não atende, defina `UNBOUND_FORWARD_DOMAINS` (`forward-first: yes`).
- **Escuta restrita** — somente loopbacks, `interface-automatic: no` (não abre o servidor como open resolver).

### Arquivos gerados

| Caminho | Conteúdo |
| --- | --- |
| `/etc/unbound/unbound.conf.d/10-network.conf` | interfaces, protocolos, `outgoing-interface`, `deny-any` |
| `/etc/unbound/unbound.conf.d/20-acl.conf` | blocos de `access-control` comentados + `refuse` |
| `/etc/unbound/unbound.conf.d/30-performance.conf` | perfil de hardware e caches |
| `/etc/unbound/unbound.conf.d/40-logging.conf` | logs, `/var/log/unbound/unbound.log` + logrotate |
| `/etc/unbound/unbound.conf.d/50-paths.conf` | `chroot`, usuário `unbound`, `root-hints` |
| `/etc/unbound/unbound.conf.d/60-dnssec.conf` | validação DNSSEC e trust anchor |
| `/etc/unbound/unbound.conf.d/70-resolver.conf` | cache, `prefetch`, `serve-expired`, rate limiting |
| `/etc/unbound/unbound.conf.d/80-blocklist.conf` | `include: "/etc/unbound/bloqueio.conf"` |
| `/etc/unbound/unbound.conf.d/85-forward.conf` | forward condicional (desativado por padrão) |
| `/etc/unbound/unbound.conf.d/90-auth-zone-root.conf` · `95-auth-zone-arpa.conf` | zonas autoritativas da raiz e `arpa.` |
| `/etc/frr/frr.conf` | iBGP com prefix-lists e `bgp router-id` |

> O Debian 13 já traz `include-toplevel: "/etc/unbound/unbound.conf.d/*.conf"` — o script remove qualquer `include:` duplicado e só aplica o restart se `unbound-checkconf` passar.

---

<a id="variaveis"></a>

## Variáveis de ambiente

Todas são opcionais; o fluxo interativo pergunta o que não foi informado.

| Variável | Onde | Função |
| --- | --- | --- |
| `SETUP_DIR` | `setup_install.sh` | Diretório local do repo (padrão `/opt/setup-server`) |
| `SETUP_REPO_URL` | `setup_install.sh` | URL do git (padrão `https://github.com/Glledson/setup-server.git`) |
| `LOG_FILE` · `LOG_TAG` | `common.sh` | Arquivo de log (padrão `/var/log/setup.log`) e tag |
| `SSH_PORT` · `SSH_PUB_KEY` | `pre-work.sh` | Porta SSH e chave pública para `root` |
| `UNBOUND_ASN` | `unbound.sh` | ASN do provedor (`AS267429` ou `267429`; `0`/`none` = sem BGP) |
| `UNBOUND_ACCESS` | `unbound.sh` | CIDRs extras autorizados no `access-control` |
| `UNBOUND_ALLOW_PRIVATE` | `unbound.sh` | `1` (padrão) libera RFC 1918/6598 comentadas; `0` omite |
| `UNBOUND_RATELIMIT` | `unbound.sh` | qps de recursão não cacheada por zona (padrão `1000`) |
| `UNBOUND_IP_RATELIMIT` | `unbound.sh` | qps por IP de origem (padrão `0`; **só ativar sem CGNAT**) |
| `UNBOUND_PROFILE` | `unbound.sh` | Força `compacto\|medio\|robusto\|alto-desempenho` |
| `UNBOUND_THREADS`, `UNBOUND_SLABS`, `UNBOUND_MSG_CACHE`, `UNBOUND_RRSET_CACHE`, `UNBOUND_NOFILE`, `UNBOUND_OUTGOING_RANGE`, `UNBOUND_QUERIES_PER_THREAD`, `UNBOUND_SO_RCVBUF`, `UNBOUND_SO_SNDBUF`… | `unbound.sh` | Sobrescrevem pontualmente o autotuning |
| `UNBOUND_FORWARD_DOMAINS` · `UNBOUND_FORWARD_ADDRS` | `unbound.sh` | Domínios do forward condicional e resolvedores (padrão `1.1.1.1 8.8.8.8`) |
| `CLIENT_NET`, `CONNTRACK_MAX`, `CONNTRACK_BUCKETS` | `unbound.sh` | Rede de clientes e limites de conntrack |

---

<a id="onde-esta-tudo"></a>

## 🗂️ Onde está tudo

| Tipo | Local |
| --- | --- |
| Log completo | `/var/log/setup.log` (`0640`) |
| Log do Unbound | `/var/log/unbound/unbound.log` (rotação semanal via logrotate) |
| Backups | `/var/backups/setup-server/` |
| Configuração do DNS | `/etc/unbound/unbound.conf.d/*.conf` |
| Blocklist local | `/etc/unbound/bloqueio.conf` |
| Repositório sincronizado | `/opt/setup-server` |

**Comandos úteis de conferência:**
```bash
unbound-checkconf
dig @127.0.0.1 google.com A
unbound-control status          # socket local /run/unbound.ctl
systemctl status unbound frr
```

---

## 🏷️ Versionamento

A versão atual é **`v0.3.1`**, definida em **um único lugar**: `PROJECT_VERSION` em `scripts/lib/common.sh` (alimenta o menu, os cabeçalhos de log e os cabeçalhos dos arquivos gerados).

A cada **mudança brusca** (novo recurso, mudança de comportamento, refatoração estrutural ou correção relevante), atualize `PROJECT_VERSION` **antes** do commit:

| Tipo | Quando | Exemplo |
| --- | --- | --- |
| `PATCH` (`0.2.x`) | Correções e ajustes sem mudar comportamento | log, ShellCheck, comentários, detecção de sources |
| `MINOR` (`0.x.0`) | Novo módulo, novo recurso ou mudança de configuração | autotuning, ACL por ASN, biblioteca comum, endurecimento |
| `MAJOR` (`x.0.0`) | Mudança incompatível com instalações anteriores | novo layout de diretórios, outro SO base |

Checklist de release: mudar `PROJECT_VERSION` → `bash -n` + `shellcheck -S style` nos `.sh` → rodar os harnesses → commit e push.

---

## 🆘 Resolução rápida

| Sintoma | Causa / ação |
| --- | --- |
| `gum: comando não encontrado` | O script instala pelo repo Charm; execute `./setup_install.sh` como root com internet |
| Resposta suja ao digitar ASN/SSH | O TTY é drenado antes de `read` em `/dev/tty`; evite pressionar teclas durante a troca de menus |
| `unbound-checkconf` falha após editar fragmento | Restaure pelo backup em `/var/backups/setup-server/` e rode `./setup_install.sh` novamente |
| Clientes atrás de CGNAT recebendo `REFUSED` | `ip-ratelimit` deve continuar `0`; use `ratelimit` por zona (`UNBOUND_RATELIMIT`) |
| Consultas IPv6 não respondem | Confira `do-ip6` em `10-network.conf`; a ACL do ASN IPv6 já está gerada e entra em vigor ao habilitar IPv6 |

---

## 📦 Estrutura do repositório

```text
setup-server/
├── setup_install.sh              # portão de entrada, sincronização e menus
├── scripts/
│   ├── lib/
│   │   └── common.sh             # versão, log, UI, progresso e entrada no TTY
│   ├── pre-work.sh               # PREPARAR (10 etapas)
│   └── services/
│       └── unbound.sh            # SERVIÇOS > DNS Recursivo (9 etapas)
├── config/
│   └── issue.net                 # banner pré-login
├── .gitattributes                # LF em todos os arquivos
├── .gitignore
├── LICENSE                       # MIT
└── README.md                     # você está aqui 👋
```

| Arquivo | Função |
| --- | --- |
| `setup_install.sh` | Validações, sincronização e menus (`gum`) |
| `scripts/lib/common.sh` | Biblioteca comum: versão, log, UI, progresso e entrada no TTY |
| `scripts/pre-work.sh` | PREPARAR: sources Debian 13, pacotes, banners e SSH |
| `scripts/services/unbound.sh` | SERVIÇOS > DNS Recursivo: Unbound + BGP (FRR) |
| `config/issue.net` | Banner pré-login |
| `LICENSE` | Licença MIT deste repositório |

---

## 📚 Material de estudo

- [Brasil Peering Forum — DNS Recursivo Anycast Hyperlocal](https://wiki.brasilpeeringforum.org/w/DNS_Recursivo_Anycast_Hyperlocal)
- [GTER51 — DNS recursivo anycast (PDF)](https://ftp.registro.br/pub/gter/gter51/08-DNS-recursivo-anycast.pdf)
- [NLnet Labs — Unbound (documentação)](https://unbound.docs.nlnetlabs.nl/)

---

<a id="contato"></a>

## 📬 Contato

**Gledsom Oliveira** — criador e mantenedor

| Canal | Endereço |
| --- | --- |
| 💬 WhatsApp | [wa.me/558596236704](https://wa.me/558596236704) |
| ✉️ E-mail | [gledsom.bash@gmail.com](mailto:gledsom.bash@gmail.com) |
| 💼 LinkedIn | [in/gledsom-oliveira](https://www.linkedin.com/in/gledsom-oliveira/) |
| 📷 Instagram | [@glledson_olliver](https://www.instagram.com/glledson_olliver/) |

---

## ⚖️ Licenças

Este projeto: **MIT** (`LICENSE`).

Software de terceiros utilizado/instalado pelos scripts (licenças dos respectivos projetos; a referência completa de cada pacote Debian está em `/usr/share/doc/<pacote>/copyright`):

| Componente | Licença |
| --- | --- |
| Bash, GNU coreutils, sed, grep, awk (gawk/mawk), systemd | GPL-2.0/GPL-3.0, LGPL-2.1+, mawk GPL-2.0 |
| `git` | GPL-2.0-only |
| `sudo` | Sudo License (permissiva, tipo ISC) |
| `gum` (Charmbracelet) | MIT |
| `curl` | curl license (derivada de MIT) |
| `wget`, `gnupg`, `whois`, `rsync`, `grc`, `man-db` | GPL-2.0-or-later / GPL-3.0-or-later |
| `jq`, `fzf` | MIT |
| `python3` | PSF License |
| `iproute2`, `ethtool`, `tree` | GPL-2.0-only |
| `unbound` (NLnet Labs) | BSD-3-Clause |
| `frr` (FRRouting) | GPL-2.0-or-later (arquivos com SPDX próprio) |
| `dnsutils` / `bind9-dnsutils` | ISC / MPL-2.0 (BIND 9 moderno) |
| `openssh-server` | BSD-2-Clause / ISC |
| `vim` | Vim License (Charityware, compatível com GPL) |
| `htop`, `mtr-tiny`, `bash-completion` | GPL-2.0-or-later |
| `bmon` | BSD-2-Clause e MIT |
| `dnstop` | BSD-3-Clause |
| `unzip` | Info-ZIP License |
| `ca-certificates` | MPL-2.0 / Mozilla CA policies |

Fontes de dados externas (RDAP registro.br, RIPEstat, whois RADB) e documentação de referência (Brasil Peering Forum, GTER) pertencem aos respectivos mantenedores e estão sujeitas aos seus termos de uso.

---

<div align="center">

*Feito com bash, `gum` e café ☕ — Gledsom Oliveira · `v0.3.1`*

</div>
