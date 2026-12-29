# Setup_Server

Automação e instalação de serviços para servidores Debian 13 (Trixie), voltada a provedores de internet e técnicos.

Repositório: https://github.com/Glledson/setup-server

## Requisitos

- Root (`sudo` ou login direto)
- Debian 13 (Trixie) com acesso à internet
- `sudo`, `gum`, `git` e `curl`: instalados automaticamente se faltarem

## Como usar

```bash
git clone https://github.com/Glledson/setup-server.git /opt/setup-server
cd /opt/setup-server
./setup_install.sh
```

O script mestre valida o ambiente, sincroniza o repositório em `/opt/setup-server` (`git pull --ff-only`) e apresenta os menus.

## Estrutura

| Arquivo | Função |
| --- | --- |
| `setup_install.sh` | Validações, sincronização e menus (`gum`) |
| `scripts/lib/common.sh` | Biblioteca comum: versão, log, UI, progresso e entrada no TTY |
| `scripts/pre-work.sh` | PREPARAR: sources Debian 13, pacotes, banners e SSH |
| `scripts/services/unbound.sh` | SERVIÇOS > DNS Recursivo: Unbound + BGP (FRR) |
| `config/issue.net` | Banner pré-login |
| `LICENSE` | Licença MIT deste repositório |

## Versionamento

A versão atual é **`v0.2.0`**, definida em um único lugar: `PROJECT_VERSION` em `scripts/lib/common.sh` (usada pelo menu, cabeçalhos de log e arquivos gerados).

A cada **mudança brusca** (novo recurso, mudança de comportamento, refatoração estrutural ou correção relevante), atualize `PROJECT_VERSION` antes do commit:

| Tipo | Quando | Exemplo |
| --- | --- | --- |
| `PATCH` (`0.1.x`) | Correções e ajustes sem mudar comportamento | log, ShellCheck, detecção de sources |
| `MINOR` (`0.x.0`) | Novo módulo, novo recurso ou mudança de configuração | autotuning, ACL por ASN, biblioteca comum |
| `MAJOR` (`x.0.0`) | Mudança incompatível com instalações anteriores | novo layout de diretórios, outro SO base |

Checklist de release: mudar `PROJECT_VERSION` → `shellcheck -S style` + `bash -n` nos `.sh` → commit e push.

## DNS Recursivo (Unbound + BGP)

- Pergunta o ASN do provedor e consulta os blocos IPv4/IPv6 via **RDAP do registro.br** (fallback: RIPEstat e whois RADB).
- `access-control` em blocos comentados: loopbacks/rede primária, redes privadas RFC 1918 e CGNAT RFC 6598 (`# [RFC1918]` / `# [RFC6598]`, liberadas por padrão; `UNBOUND_ALLOW_PRIVATE=0` omite), blocos do ASN (`# [AS<n>] <titular>`) e exceções via `UNBOUND_ACCESS`; todo o resto é `refuse`.
- Gera tuning automático baseado em CPU/RAM (wiki BPF + NLnet Labs): threads, slabs, caches, buffers, `LimitNOFILE` e THP.
- **DNSSEC habilitado**; encaminhamento para `1.1.1.1`/`8.8.8.8` vem **desativado** (ativável só para domínios específicos via `UNBOUND_FORWARD_DOMAINS`).
- Endurecimento: `unwanted-reply-threshold: 1000000`, `ratelimit` por zona (`UNBOUND_RATELIMIT`, padrão `1000`), `ip-ratelimit` desativado por padrão para não penalizar CGNAT (`UNBOUND_IP_RATELIMIT`), `cache-min-ttl: 10` e `::/0 refuse` explícito.
- Configuração em `/etc/unbound/unbound.conf.d/*.conf`, validada por `unbound-checkconf` antes do restart.
- Logs: `/var/log/setup.log` | Backups: `/var/backups/setup-server/`.

Material de estudo: [wiki BPF — DNS Recursivo Anycast Hyperlocal](https://wiki.brasilpeeringforum.org/w/DNS_Recursivo_Anycast_Hyperlocal) e [GTER51 — DNS recursivo anycast](https://ftp.registro.br/pub/gter/gter51/08-DNS-recursivo-anycast.pdf).

## Contato

**Gledsom Oliveira** — [WhatsApp](https://wa.me/558596236704) · [E-mail](gledsom.bash@gmail.com) · [LinkedIn](https://www.linkedin.com/in/gledsom-oliveira/) · [Instagram](https://www.instagram.com/glledson_olliver/)

## Licenças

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
