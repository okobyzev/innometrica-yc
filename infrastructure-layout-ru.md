# Раскладка инфраструктуры (Yandex Cloud)

Текущая целевая раскладка для переезда с VM + Docker на Kubernetes (k3s). Подробности и обоснования — в [k8s-migration-plan.md](k8s-migration-plan.md), Terraform-код — в [infra/](infra/). Все адреса, зоны, размеры и диски заданы переменными в `infra/00-base/variables.tf`; изменения вносятся там или в `terraform.tfvars`.

**Жёсткие лимиты:** 16 vCPU и 30 ГБ RAM на всё. Раскладка использует их ровно; Terraform отклоняет план, который их превышает (`vcpu_budget`, `ram_budget_gb`).

## 1. Общая схема

```mermaid
flowchart TB
    users(["Пользователи"])
    admins(["Администраторы и разработчики"])

    subgraph YC["Yandex Cloud, регион ru-central1, VPC 10.10.0.0/16"]
        subgraph ZA["Зона ru-central1-a, 10.10.1.0/24"]
            prod["k3s-prod 10.10.1.10<br/>6 vCPU / 12 ГБ<br/>k3s server (etcd)<br/>прод-приложения, MySQL primary<br/>Traefik, мониторинг, логи, Flux"]
        end
        subgraph ZE["Зона ru-central1-e, 10.10.2.0/24"]
            nonprod["k3s-nonprod 10.10.2.10<br/>6 vCPU / 12 ГБ<br/>k3s agent<br/>MySQL standby, staging, CI"]
            gitlab["gitlab 10.10.2.20<br/>2 vCPU 50% / 5 ГБ<br/>GitLab, registry, CA"]
        end
        subgraph ZD["Зона ru-central1-d, 10.10.3.0/24"]
            vpn["vpn 10.10.3.10<br/>2 vCPU 20% / 1 ГБ<br/>OpenVPN, DNS"]
        end
        nat["NAT-шлюз<br/>исходящий интернет"]
        s3[("Object Storage<br/>7 бакетов, KMS")]
    end

    users -->|"HTTPS 80/443<br/>app/api.innometrica.pro"| prod
    admins -->|"OpenVPN 1194/udp"| vpn
    vpn -->|"клиенты 10.8.0.0/24"| prod
    vpn --> nonprod
    vpn --> gitlab
    prod <-->|"semi-sync репликация"| nonprod
    gitlab -.-> nat
    prod -->|"бэкапы"| s3
    nonprod -->|"дампы MySQL"| s3
    gitlab -->|"бэкапы GitLab, PKI"| s3
```

То же в текстовом виде:

```text
                         Интернет
             80/443 │                    │ 1194/udp
                    ▼                    ▼
┌─ ru-central1-a ─────────┐ ┌─ ru-central1-e ─────────┐ ┌─ ru-central1-d ──────┐
│ k3s-prod   10.10.1.10   │ │ k3s-nonprod 10.10.2.10  │ │ vpn     10.10.3.10   │
│ 6 vCPU / 12 GB          │ │ 6 vCPU / 12 GB          │ │ 2 vCPU 20% / 1 GB    │
│ k3s server (etcd)       │ │ k3s agent, taint        │ │ OpenVPN, dnsmasq     │
│ Traefik, cert-manager   │ │ MySQL standby ◄─────────┼─┤ маршрут 10.8.0.0/24  │
│ Spring Boot, Symfony    │ │   semi-sync (RPO 0)     │ └──────────────────────┘
│ MySQL primary ──────────┼─► staging (Spring+nginx)  │
│ мониторинг, Loki,       │ │ CI: 1 сборка за раз     │
│ Velero, Flux            │ ├─────────────────────────┤
│ статический публ. IP    │ │ gitlab  10.10.2.20      │
└─────────────────────────┘ │ 2 vCPU 50% / 5 GB       │
                            │ GitLab + registry, CA   │
                            │ только приватный адрес  │
                            └─────────────────────────┘
```

## 2. Виртуальные машины

Платформа `standard-v3` (Intel Ice Lake), образ Ubuntu 24.04 LTS, все диски `network-ssd`.

| VM | Зона | Приватный IP | vCPU | RAM | Диски | Публичный IP | Назначение |
|---|---|---|---|---|---|---|---|
| `k3s-prod` | ru-central1-a | 10.10.1.10 | 6 (100%) | 12 ГБ | 40 ГБ системный + 100 ГБ данные | статический | k3s server, прод-приложения, MySQL primary, платформенные сервисы |
| `k3s-nonprod` | ru-central1-e | 10.10.2.10 | 6 (100%) | 12 ГБ | 80 ГБ системный (образы, кэш сборок) + 64 ГБ данные | статический (резерв на время восстановления) | k3s agent: MySQL standby, staging, CI |
| `gitlab` | ru-central1-e | 10.10.2.20 | 2 (50%) | 5 ГБ + 3 ГБ swap | 30 ГБ системный + 200 ГБ данные | нет (выход через NAT) | GitLab Omnibus, container registry, easy-rsa CA |
| `vpn` | ru-central1-d | 10.10.3.10 | 2 (20%) | 1 ГБ | 15 ГБ системный | статический | OpenVPN, внутренний DNS (dnsmasq) |
| **Итого** | | | **16** | **30 ГБ** | **529 ГБ SSD** | **3** | |

Диски с данными отделены от системных: при пересоздании VM (`tofu apply -replace`) они переподключаются и данные сохраняются. Для каждого диска с данными — ежедневный снимок, хранится 7 штук.

## 3. Сеть

| Компонент | Значение |
|---|---|
| VPC | `10.10.0.0/16` |
| Подсети | a: `10.10.1.0/24`, e: `10.10.2.0/24`, d: `10.10.3.0/24` |
| Клиенты VPN | `10.8.0.0/24`; статический маршрут в VPC `10.8.0.0/24 → 10.10.3.10`, исходные IP клиентов сохраняются |
| NAT-шлюз | исходящий интернет для VM без публичного IP (`gitlab`) |
| Pod / Service CIDR | `10.42.0.0/16` / `10.43.0.0/16` |
| Публичный домен | `innometrica.pro`: `app`, `api` → IP `k3s-prod`, TTL 300 с; DNS ведётся вручную |
| Внутренний домен | `int.innometrica.pro` (dnsmasq на `vpn`): `gitlab`, `registry` → gitlab; `k3s`, `grafana`, `staging-api` → k3s-prod |

**Группы безопасности** (вместо файрвола на хостах):

| Группа | Входящий трафик | Применена к |
|---|---|---|
| `internal` | всё из VPC `10.10.0.0/16` и из сети VPN `10.8.0.0/24`; ICMP | все VM |
| `web` | TCP 80, 443 из интернета | `k3s-prod`, `k3s-nonprod` |
| `vpn` | UDP 1194 из интернета; аварийный SSH (22) только с IP из `breakglass_ssh_cidrs` | `vpn` |

Доступ к k8s API (6443), SSH, GitLab и registry — **только через VPN**. Из интернета открыты только 80/443 на прод-узле и 1194/udp на VPN.

## 4. Размещение нагрузок в кластере

```mermaid
flowchart LR
    subgraph P["k3s-prod (tier=prod)"]
        apps["apps: Spring Boot, Symfony + nginx"]
        dataP["data: MySQL primary"]
        plat["kube-system: Traefik, CoreDNS<br/>cert-manager, monitoring<br/>flux-system, velero"]
    end
    subgraph N["k3s-nonprod (tier=nonprod, taint dedicated=nonprod)"]
        dataN["data: MySQL standby<br/>(высший приоритет)"]
        stg["staging: Spring Boot + nginx<br/>(квота 1,25 / 1,5 ГиБ)"]
        ci["ci: GitLab Runner, 1 сборка<br/>(квота 4,25 / 5,75 ГиБ, 4,5 ядра)"]
    end
    dataP -->|"semi-sync"| dataN
```

| Узел | Запросы CPU | Запросы памяти | Запас |
|---|---|---|---|
| `k3s-prod` | ≈ 3,35 ядра из 6 | ≈ 8,8 ГиБ из 11,2 | ≈ 2,6 ядра / 2,4 ГиБ (из них 2 ГиБ — под автомасштабирование Spring до 4 реплик) |
| `k3s-nonprod` | ≈ 3,9 ядра из 6 | ≈ 7,8 ГиБ из 11,2 | лимиты ≈ 9,6 ГиБ, перерасхода нет; при аварии CI и staging гасятся, освобождая ≈ 7,5 ГиБ под прод |

## 5. Хранилище (Object Storage)

Все бакеты — с версионированием и шифрованием SSE-KMS. У каждого писателя свой сервисный аккаунт и ключ с доступом только к своему бакету.

| Бакет | Кто пишет | Содержимое | Срок хранения | Object Lock | Права писателя |
|---|---|---|---|---|---|
| `innometrica-mysql` | бэкап-задача на standby | дампы `hourly/`, `daily/`, `weekly/`, поток `binlog/` | 2 дня / 14 дней / 8 недель / 8 дней | 14 дней | только загрузка |
| `innometrica-etcd` | k3s server | ежечасные снимки etcd | 7 дней | 14 дней | загрузка и удаление (k3s сам чистит) |
| `innometrica-gitlab` | VM `gitlab` | `backups/` (бэкапы, секреты, конфиг) и `pki/` (зашифрованный CA) | 30 дней; `pki/` бессрочно | 14 дней | только загрузка |
| `innometrica-velero` | Velero | манифесты и тома кластера | 14 дней (чистит Velero) | — | загрузка и удаление |
| `innometrica-logs` | Loki | логи | 14 дней (+30 дней страховка) | — | загрузка и удаление |
| `innometrica-reports` | Symfony, позже Spring | PDF-отчёты | 180 дней | по решению (вопрос 8 плана) | загрузка и удаление |
| `innometrica-tfstate` | администраторы (Terraform) | состояние Terraform | старые версии 90 дней | — | сервисный аккаунт terraform |

## 6. Перечень ресурсов для заказа и квот

| Ресурс | Количество |
|---|---|
| vCPU / RAM | 16 / 30 ГБ |
| Виртуальные машины | 4 |
| Диски SSD | 7 шт., 529 ГБ (4 системных + 3 с данными) |
| Снимки дисков | до 21 (7 ежедневных на каждый диск с данными) |
| Статические публичные IPv4 | 3 |
| VPC / подсети / NAT-шлюз / таблица маршрутов | 1 / 3 / 1 / 1 |
| Группы безопасности | 3 |
| Бакеты Object Storage | 7 |
| Ключи KMS | 1 (ротация раз в год) |
| Сервисные аккаунты со статическими ключами | 7 |

У новых каталогов Yandex Cloud часто низкие лимиты по vCPU, статическим IP и объёму SSD — их стоит проверить и при необходимости запросить увеличение заранее.

**Готовится вручную, вне Terraform:**
- DNS-записи у регистратора `innometrica.pro` (после первого применения их выводит `tofu output manual_dns_records`);
- облако и каталог Yandex Cloud с включённым биллингом, один администратор каталога для первого запуска `00-state`;
- Git-репозиторий для Flux (на новом GitLab);
- SSH-ключ администратора и, при необходимости, IP офиса для аварийного SSH;
- менеджер паролей: ключ Terraform, age-ключ шифрования бэкапа CA, пароль CA, аварийный сертификат VPN.

## 7. Версии

| Компонент | Версия |
|---|---|
| Kubernetes | 1.35 (k3s `v1.35.10+k3s1`), та же минорная версия, что предлагает Yandex Managed Kubernetes |
| Terraform-провайдер | `yandex-cloud/yandex` ~> 0.244 (из `registry.terraform.io`) |
| ОС | Ubuntu 24.04 LTS |
| MySQL | 8.4, своя установка в кластере (управляемый MySQL отклонён из-за стоимости) |
