# Раскладка инфраструктуры (Yandex Cloud)

Текущая целевая раскладка для переезда с VM + Docker на Kubernetes (k3s). Подробности и обоснования — в [k8s-migration-plan.md](k8s-migration-plan.md), Terraform-код — в [infra/](infra/). Все адреса, зоны, размеры и диски заданы переменными в `infra/00-base/variables.tf`; изменения вносятся там или в `terraform.tfvars`.

**Жёсткие лимиты:** 16 vCPU и 30 ГБ RAM на всё. Раскладка занимает все 16 vCPU и все 30 ГБ; Terraform отклоняет план, который превышает лимит (`vcpu_budget`, `ram_budget_gb`).

## 1. Общая схема

```mermaid
flowchart TB
    users(["Пользователи"])
    admins(["Администраторы и разработчики"])

    subgraph YC["Yandex Cloud, регион ru-central1, VPC 10.10.0.0/16"]
        subgraph ZA["Зона ru-central1-a, 10.10.1.0/24"]
            prod["k3s-prod 10.10.1.10<br/>4 vCPU 50% / 12 ГБ<br/>k3s server (etcd)<br/>прод-приложения, MySQL primary<br/>Traefik, мониторинг, логи, Flux"]
        end
        subgraph ZE["Зона ru-central1-e, 10.10.2.0/24"]
            nonprod["k3s-nonprod 10.10.2.10<br/>4 vCPU 50% / 12 ГБ<br/>k3s server, etcd<br/>MySQL standby, staging, CI"]
            gitlab["gitlab 10.10.2.20<br/>4 vCPU 20% / 4 ГБ<br/>GitLab, registry, CA"]
        end
        subgraph ZD["Зона ru-central1-d, 10.10.3.0/24"]
            vpn["k3s-d 10.10.3.10<br/>4 vCPU 50% / 2 ГБ<br/>k3s server, etcd<br/>OpenVPN, DNS"]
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
    gitlab -->|"бэкапы GitLab"| s3
```

То же в текстовом виде:

```text
                         Интернет
             80/443 │                    │ 1194/udp
                    ▼                    ▼
┌─ ru-central1-a ─────────┐ ┌─ ru-central1-e ─────────┐ ┌─ ru-central1-d ──────┐
│ k3s-prod   10.10.1.10   │ │ k3s-nonprod 10.10.2.10  │ │ k3s-d   10.10.3.10   │
│ 4 vCPU 50% / 12 GB      │ │ 4 vCPU 50% / 12 GB      │ │ 4 vCPU 50% / 2 GB    │
│ k3s server (etcd)       │ │ k3s server, taint       │ │ k3s server (etcd)    │
│ Traefik, cert-manager   │ │ MySQL standby ◄─────────┼─┤ маршрут 10.8.0.0/24  │
│ Spring Boot, Symfony    │ │   semi-sync (RPO 0)     │ └──────────────────────┘
│ MySQL primary ──────────┼─► staging (Spring+nginx)  │
│ мониторинг, Loki,       │ │ CI: 1 сборка за раз     │
│ Velero, Flux            │ ├─────────────────────────┤
│ статический публ. IP    │ │ gitlab  10.10.2.20      │
└─────────────────────────┘ │ 4 vCPU 20% / 4 GB       │
                            │ GitLab + registry, CA   │
                            │ только приватный адрес  │
                            └─────────────────────────┘
```

## 2. Виртуальные машины

Платформа `standard-v3` (Intel Ice Lake), образ Ubuntu 24.04 LTS. Все системные диски — `network-hdd`. Диски данных k3s — `network-ssd`: на них MySQL и etcd. База GitLab остаётся на `network-hdd`.

| VM | Зона | Приватный IP | vCPU | RAM | Диски | Публичный IP | Назначение |
|---|---|---|---|---|---|---|---|
| `k3s-prod` | ru-central1-a | 10.10.1.10 | 4 (50%) | 12 ГБ | 20 ГБ HDD системный + 16 ГБ SSD данные | статический | k3s server, прод-приложения, MySQL primary, платформенные сервисы |
| `k3s-nonprod` | ru-central1-e | 10.10.2.10 | 4 (50%) | 12 ГБ | 80 ГБ HDD системный (образы, кэш сборок) + 16 ГБ SSD данные | нет (NAT, только через VPN) | k3s server: MySQL standby, staging, CI, голос etcd |
| `gitlab` | ru-central1-e | 10.10.2.20 | 4 (20%) | 4 ГБ + 3 ГБ swap | 30 ГБ HDD системный + 80 ГБ HDD данные | нет (выход через NAT) | GitLab Omnibus, container registry |
| `k3s-d` | ru-central1-d | 10.10.3.10 | 4 (50%) | 2 ГБ | 15 ГБ HDD системный + 8 ГБ SSD данные | статический (только OpenVPN) | k3s server (голос etcd, без подов), OpenVPN, dnsmasq |
| **Итого** | | | **16** | **30 ГБ** | **40 ГБ SSD + 225 ГБ HDD** | **2** | |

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
| Внутренний домен | `int.innometrica.pro` (dnsmasq на `k3s-d`): `gitlab`, `registry` → gitlab; `k3s`, `grafana`, `staging-api` → k3s-prod |

**Группы безопасности** (вместо файрвола на хостах):

| Группа | Входящий трафик | Применена к |
|---|---|---|
| `internal` | всё из VPC `10.10.0.0/16` и из сети VPN `10.8.0.0/24`; ICMP | все VM |
| `web` | TCP 80, 443 из интернета | `k3s-prod` |
| `vpn` | UDP 1194 из интернета; аварийный SSH (22) только с IP из `breakglass_ssh_cidrs` | `k3s-d` |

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
| `k3s-prod` | ≈ 3,35 ядра из 4 | ≈ 8,8 ГиБ из 11,2 | ≈ 0,65 ядра / 2,4 ГиБ (хватает на 3-ю реплику Spring, 4-я не помещается) |
| `k3s-nonprod` | ≈ 3,9 ядра из 6 | ≈ 7,8 ГиБ из 11,2 | лимиты ≈ 9,6 ГиБ, перерасхода нет; при аварии CI и staging гасятся, освобождая ≈ 7,5 ГиБ под прод |

## 5. Хранилище (Object Storage)

Все бакеты — с версионированием и шифрованием SSE-KMS. У каждого писателя свой сервисный аккаунт и ключ с доступом только к своему бакету.

| Бакет | Кто пишет | Содержимое | Срок хранения | Object Lock | Права писателя |
|---|---|---|---|---|---|
| `innometrica-mysql` | бэкап-задача на standby | дампы `hourly/`, `daily/`, `weekly/`, поток `binlog/` | 2 дня / 14 дней / 8 недель / 8 дней | 14 дней | только загрузка |
| `innometrica-etcd` | k3s server | ежечасные снимки etcd | 7 дней | 14 дней | загрузка и удаление (k3s сам чистит) |
| `innometrica-gitlab` | VM `gitlab` | `backups/` (бэкапы, секреты, конфиг). CA OpenVPN на машине администратора, не в бакете | 30 дней | 14 дней | только загрузка |
| `innometrica-velero` | Velero | манифесты и тома кластера | 14 дней (чистит Velero) | — | загрузка и удаление |
| `innometrica-logs` | Loki | логи | 14 дней (+30 дней страховка) | — | загрузка и удаление |
| `innometrica-reports` | Symfony, позже Spring | PDF-отчёты | 180 дней | по решению (вопрос 8 плана) | загрузка и удаление |
| `innometrica-tfstate` | администраторы (Terraform) | состояние Terraform | старые версии 90 дней | — | сервисный аккаунт terraform |

## 6. Перечень ресурсов для заказа и квот

| Ресурс | Количество |
|---|---|
| vCPU / RAM | 16 / 30 ГБ |
| Виртуальные машины | 4 |
| Диски | 3 SSD, 40 ГБ (16+16+8 ГБ, etcd и MySQL); 5 HDD, 225 ГБ (4 системных + данные GitLab) |
| Снимки дисков | до 28 (7 ежедневных на каждый из 4 дисков с данными) |
| Статические публичные IPv4 | 2 (`k3s-prod` и `k3s-d`) |
| VPC / подсети / NAT-шлюз / таблица маршрутов | 1 / 3 / 1 / 1 |
| Группы безопасности | 3 |
| Бакеты Object Storage | 7 |
| Ключи KMS | 1 (ротация раз в год) |
| Сервисные аккаунты со статическими ключами | 7 новых: 6 писателей бакетов и `s3-tfstate`. Аккаунт оператора Terraform уже есть и здесь не создаётся |

У новых каталогов Yandex Cloud часто низкие лимиты по vCPU, статическим IP и объёму SSD — их стоит проверить и при необходимости запросить увеличение заранее.

**Готовится вручную, вне Terraform:**
- DNS-записи у регистратора `innometrica.pro` (после первого применения их выводит `tofu output manual_dns_records`);
- облако и каталог Yandex Cloud с включённым биллингом; сервисный аккаунт Terraform уже создан, его IAM-токен передаётся в `YC_TOKEN`;
- Git-репозиторий для Flux (на новом GitLab);
- SSH-ключ администратора и, при необходимости, IP офиса для аварийного SSH;
- менеджер паролей: статический ключ `s3-tfstate` (вывод `00-state`), age-ключ шифрования бэкапа CA, пароль CA, аварийный сертификат VPN.

## 7. Версии

| Компонент | Версия |
|---|---|
| Kubernetes | 1.35 (k3s `v1.35.10+k3s1`), та же минорная версия, что предлагает Yandex Managed Kubernetes |
| Terraform-провайдер | `yandex-cloud/yandex` ~> 0.244 (из `registry.terraform.io`) |
| ОС | Ubuntu 24.04 LTS |
| MySQL | 8.4, своя установка в кластере (управляемый MySQL отклонён из-за стоимости) |
