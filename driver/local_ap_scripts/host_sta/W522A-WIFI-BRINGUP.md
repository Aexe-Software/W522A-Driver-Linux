# W522A / W155S1 — как поднять WiFi на Tanix W2 (Amlogic, Ubuntu)

> Практическое руководство по полному циклу: загрузка модулей → SDIO-энумерация →
> драйвер → ассоциация → маршрутизация failover → обход багов прошивки → watchdog.
> Всё, что здесь описано, развёрнуто и провалидировано на живом боксе
> (kernel 6.18.64-meson64, Ubuntu 26.10), включая реальный cable-pull failover.
> Хост-часть оформлена патчем: `w522a-host-bringup.patch` (для репозитория драйвера).

---

## 1. TL;DR

WiFi на этой плате поднимается цепочкой из трёх модулей + хост-скриптов, и у чипа
W155S1 есть **два бага прошивки**, которые без обходов делают WiFi бесполезным:

1. **Очередь AC_BE в прошивке мертва** → весь обычный TCP/UDP (DSCP 0) никогда не
   уходит в эфир. Обход: пометить весь egress wifi через `DSCP CS6` (mangle) —
   трафик поедет через живую очередь AC_VO.
2. **Клин всего чипа под TX-heavy bulk** (upload ~16 МБ+) → чип умирает в обе стороны,
   ассоциация при этом выглядит живой. Фикс: `cfg_txaggr=0` в `/etc/aml-wifi/aml_wifi_drv_cfg_sta.conf`
   (выключить TX A-MPDU для STA) — проверено: 96 МБ upload без единого клина и даже быстрее
   (32-40 Мбит/с). Watchdog `w5watch` остаётся страховкой.

После обходов: **пинги, DNS, TCP/UDP, HTTP, SSH — всё работает через WiFi**,
включая прозрачный failover при выдёргивании eth0 (0 потерь в тесте).

## 2. Железо и стек

| Компонент | Что это |
|---|---|
| Плата | Tanix W2, Amlogic SM1-класс (dts-референс в дереве драйвера: `meson-sm1-x96-max-plus-w100-v2.1.dts`) |
| Ядро / ОС | 6.18.64-meson64, Ubuntu 26.10 |
| Ethernet | `eth0`, meson8b-dwmac, RMII 100 Мбит — **primary** (metric 100) |
| WiFi-модуль | W155S1 (Fn-Link), WiFi+BT combo, **SDIO** |
| WiFi-хост | SDIO-контроллер `fe088000.mmc` (meson-gx-mmc); при живом чипе на шине **7 SDIO-устройств** |
| Драйвер | `vlsicomm` (vendor-линейка aml, локально доведён до v29h); netdev называется **w522a** |
| Роль | STA (клиент роутера), 2.4 ГГц, WPA2-PSK/CCMP; **fallback**-нога (metric 600) |

## 3. Цепочка загрузки (архитектура)

```
w1g16.ko            32кГц sleep-clock чипа (insmod из /root/w1g16/ + params.txt)
   └─> aml_sdio.ko  SDIO-glue модуль (modprobe; лежит в /lib/modules/.../aml-w1/)
        └─> [rebind fe088000.mmc при пустой шине + settle >=60с]   ← тёплый ребут = «грязный» чип
             └─> insmod vlsicomm.ko poll_interval_us=10000 adaptive_poll=0
                  └─> netdev w522a
                       └─> wpa_supplicant@w522a (systemctl --no-block)
                            └─> systemd-networkd: DHCP, RouteMetric=600 (инертный профиль)
                                 └─> mangle: весь egress w522a -> DSCP CS6 (AC_VO)   ← обход бага #1
                                      └─> w5watch.service: probe -> bounce            ← обход бага #2
```

Скрипт `w1-bringup.sh` прогоняет всё это идемпотентно (бюджет 12 минут), переживает
тёплые и холодные старты. Типичное время: ~84с (холодный), ~2.5 мин (тёплый, с rebind).

## 4. Баги прошивки W155S1 и их обходы

### 4.1. Мёртвая очередь AC_BE («пинги работают, TCP — нет»)

Драйвер раскладывает исходящий трафик по WMM-очередям **по DSCP-метке IP-заголовка**
(`wifi_mac_classify`: `tos >> 5` = TID; TID 0 → AC_BE, TID 4/5 → AC_VI, TID 6/7 → AC_VO).
Дефолтный `latency_classify=1` дополнительно перебрасывает ICMP/ARP/DHCP/EAPOL/чистые
TCP-ACK в AC_VO. У прошивки чипа **очередь AC_BE (TID 0) не передаёт ни одного кадра**:
SYN уходит из ядра (tcpdump-тап на w522a его видит), но в эфир не попадает никогда.

Симптом: ассоциация и пинги живут, весь TCP/UDP мёртв (даже к роутеру:80).

Эксперимент-доказательство (TCP через w522a, поле TOS задаёт очередь):

| TOS/DSCP | TID/очередь | Результат |
|---|---|---|
| 0x00 (обычный трафик) | TID 0 / AC_BE | FAIL (timeout) |
| 0x80 (CS4) | TID 4 / AC_VI | OK |
| 0xC0 (CS6) | TID 6 / AC_VO | OK |
| 0xE0 (CS7) | TID 7 / AC_VO | OK |

**Обход (без патча драйвера):**

```bash
iptables  -t mangle -A POSTROUTING -o w522a -j DSCP --set-dscp-class CS6
ip6tables -t mangle -A POSTROUTING -o w522a -j DSCP --set-dscp-class CS6  # впрок (v6 пока link-local)
```

Правило применяется в `w1-bringup.sh` при каждой загрузке (инертно: `-o w522a`
матчится в момент отправки кадра, правило можно ставить до появления интерфейса).
`latency_classify` оставляем =1 (он всё равно спасает ARP/DHCP/EAPOL).

### 4.2. Полный клин чипа под TX-heavy bulk

После ~16 МБ+ **непрерывной передачи наружу** (upload; download 120 МБ+ терпит) чип
умирает целиком: TX мёртв (только ретрансмиссии из ядра), RX мёртв (tcpdump не видит
даже маячков AP), ARP `FAILED` — при этом `wpa_state=COMPLETED`, сигнал −31 dBm,
dmesg чист. Похоже на переполнение BA/A-MPDU очередей прошивки (txaggr_sta=1).

**Лечение: 3-секундный bounce интерфейса** (rmmod на живой системе ЗАПРЕЩЁН):

```bash
ip link set w522a down; sleep 3; ip link set w522a up
```

Полное восстановление ~5с; далее re-auth ~10с и переходное окно 1–2.5 мин
(«переходные потери» после каждой ассоциации — особенность драйвера, самолечится).

**Автоматизация — `w5watch.service`**: ping к AP через w522a каждые 10с; 3 подряд
FAIL (~40с) → bounce → settle 90с. Закрытый цикл проверен: искусственный клин →
детект → 1–2 bounce → стабильно за ~3 мин. eth0 не участвует, ARP/DHCP w522a
переживают bounce.

**Фикс (проверен: boot #7 + t11): `cfg_txaggr=0`** в `/etc/aml-wifi/aml_wifi_drv_cfg_sta.conf`
отключает TX A-MPDU для STA — убирает сам триггер клина. Тест t11: 6×16МБ upload подряд
(96 МБ; прежний порог — клин на первом же 16МБ) — ноль клинов, ICMP 0% потерь после каждого
upload и 2 мин наблюдения, watchdog молчал. Неожиданный бонус: upload стал **быстрее** —
32-40 Мбит/с без агрегации (с txaggr=1 чип умирал после ~1МБ). Download не изменился
(~11.8 Мбит/с — RX-агрегация не тронута). Конфиг применяется при insmod; в репо sta.conf
тоже `cfg_txaggr=0`. w5watch остаётся включённым как страховка (нулевая цена).

### 4.3. «Грязный» чип на тёплом ребуте

При тёплом reboot probe драйвера уходит в `mmc_hw_reset`, карта слетает, insmod
фэйлится. Лечение — в самом `w1-bringup.sh`: цикл «rebind (unbind/bind
`fe088000.mmc`) → settle ≥60с → insmod» с повторами. При живой шине (7 устройств)
insmod с первой попытки.

## 5. Состав файлов (хост-часть)

Хост-часть лежит в патче `w522a-host-bringup.patch` (каталог `driver/local_ap_scripts/host_sta/`
репозитория драйвера). Развёрнутые на боксе файлы:

| Файл на боксе | Источник |
|---|---|
| `/usr/local/sbin/w1-bringup.sh` | bringup v6 (rebind-цикл + insmod + mangle + wpa `--no-block`) |
| `/usr/local/sbin/w5watch.sh` | watchdog клина |
| `/etc/systemd/system/w1-bringup.service` | oneshot, TimeoutStartSec=900, enabled |
| `/etc/systemd/system/w5watch.service` | simple, Restart=always, enabled |
| `/etc/systemd/system/wpa_supplicant@w522a.service.d/override.conf` | After/Wants w1-bringup + Restart=on-failure |
| `/etc/systemd/network/20-w522a.network` | **инертный DHCP + RouteMetric=600** (см. §7.2) |
| `/etc/wpa_supplicant/wpa_supplicant-w522a.conf` | ssid/psk (секрет! 0600) |
| `/root/w1g16/` | w1g16.ko + params.txt (`g16=-1 monms=60000 pwmen=1 pwmgate=1 pwmhi=366 pwmlo=366`) |
| `/root/w522a/driver/vlsicomm.ko` | сам драйвер (insmod явным путём) |
| `/lib/modules/.../aml-w1/aml_sdio.ko` | SDIO-glue (modprobe; ставится install.sh + depmod) |
| `/lib/firmware/aml/aml_wifi_rf*.txt` | RF-калибровка чипа |
| `/etc/aml-wifi/aml_wifi_drv_cfg_{0,ap,sta,monitor}.conf` + `wifimac.txt` | внешние профили драйвера (kmsg «external-profile base applied»; sta.conf управляет `cfg_txaggr` и пр.); wifimac.txt задаёт MAC станции |
| `/etc/modprobe.d/w522a.conf` | `options vlsicomm sdioclk=100000000` — **инертен** (vlsicomm грузится insmod'ом; живой sdioclk = 200000000, дефолт драйвера) |
| `/etc/modules-load.d/w522a.conf.disabled-w1` | autoload vlsicomm **намеренно отключён** — модуль грузит только w1-bringup.sh (insmod с параметрами) |
| `/etc/systemd/system/w1-netconsole.service` | (опц.) UDP-стрим kmsg → хост диагностики |

## 6. Установка с нуля

1. **Модули**: собрать и поставить из репозитория драйвера (см. `install.sh` в корне):
   `aml_sdio.ko`, `vlsicomm.ko` → `/lib/modules/$(uname -r)/kernel/drivers/net/wireless/aml-w1/`
   (проверка: `modinfo -n aml_sdio vlsicomm`), затем `depmod -a`.
   `w1g16.ko` + `params.txt` → `/root/w1g16/` (гружится insmod'ом, не modprobe).
2. **Прошивка**: `/lib/firmware/aml/aml_wifi_rf.txt`, `aml_wifi_rf_fn_link.txt`.
3. **Конфиги драйвера**: `cp driver/local_ap_scripts/aml_wifi_drv_cfg_*.conf /etc/aml-wifi/`
   (+ при необходимости `wifimac.txt`). Драйвер читает внешние профили из `/etc/aml-wifi/`
   (kmsg «external-profile base applied»); в `/lib/firmware/aml/` — только RF-таблицы.
   Примечание: `install.sh` в корне репо ждёт layout `config/`+`firmware/` рядом с собой —
   в этом дереве всё вложено в `driver/`, так что конфиги ставятся вручную.
4. **Хост-часть**: применить патч в репо и выполнить
   `driver/local_ap_scripts/host_sta/INSTALL.md` (cp скриптов/юнитов, конфиг wpa с
   реальными ssid/psk, `systemctl enable --now w1-bringup w5watch`).
5. **Ребут** — далее всё автономно.

Применение патча на боксе:

```bash
cd /root/w522a
git apply --stat w522a-host-bringup.patch   # посмотреть
git apply w522a-host-bringup.patch          # применить
```

## 7. Грабли, на которые уже наступили (НЕ ПОВТОРЯТЬ)

### 7.1. `rmmod vlsicomm` на живой системе — НИКОГДА
Разгрузка модуля на живом боксе валит систему. Единственный допустимый способ
«перезапустить WiFi» — bounce интерфейса (см. §4.2) либо ребут.

### 7.2. Статический Address в networkd-профиле w522a — НИКОГДА
`Address=192.168.0.x/24` в `20-w522a.network` создаёт on-link маршрут
`192.168.0.0/24 dev w522a` с metric 0, который перекрывает eth0 → **все ответы
LAN-клиентам уходят в несвязанный wifi → «смерть сети» при живом ядре**.
Профиль должен быть инертным: `DHCP=yes` + `RouteMetric=600`.

### 7.3. Параметры драйвера через modprobe.d НЕ применяются
vlsicomm грузится явным `insmod` с аргументами из `w1-bringup.sh`
(`poll_interval_us=10000 adaptive_poll=0`). Менять параметры — только там + ребут.
Runtime-writable через `/sys/module/vlsicomm/parameters/`: `latency_classify`,
`adaptive_poll`, `poll_interval_us` (остальные read-only).

Факты по этому боксу: `/etc/modprobe.d/w522a.conf` (`options vlsicomm sdioclk=100000000`)
в insmod-потоке **инертен** — живое `sdioclk` = 200000000 (дефолт драйвера). Автозагрузка
через modules-load отключена намеренно (`/etc/modules-load.d/w522a.conf.disabled-w1`):
единственный загрузчик vlsicomm = w1-bringup.sh с нужными параметрами.

### 7.4. `systemctl start wpa` блокирующе из юнита — нельзя
Лочит logind-стек → sshd без баннера ~11 минут. Только `systemctl start --no-block
wpa_supplicant@w522a.service` (как в w1-bringup.sh).

### 7.5. Тесты failover — только быстрый TcpClient
`Test-NetConnection` (и прочие тяжёлые пробы ~3.5 мин) успевают дождаться возврата
eth0 → ложное «TCP OPEN». Правильно: `TcpClient.ConnectAsync().Wait(1500)` в цикле
10с. И помнить: в dual-homed ответ бокса может уйти по eth0 (arp_ignore=0) —
доказателен только тест в wifi-only фазе (eth0 down / кабель выдернут).

### 7.6. Секреты
PSK из `/etc/wpa_supplicant/wpa_supplicant-w522a.conf` не публиковать (в патче —
template с заглушками).

## 8. Валидация после установки

```bash
# 1) юниты
systemctl is-active w1-bringup w5watch wpa_supplicant@w522a
systemctl show w1-bringup -p ExecMainStatus          # =0

# 2) интерфейс/ассоциация/адрес
ip -br addr show w522a                               # 192.168.0.102/24 metric 600
wpa_cli -i w522a status | grep -E 'wpa_state|ssid'   # COMPLETED

# 3) обход бага #1 применён
iptables -t mangle -S POSTROUTING | grep w522a       # DSCP --set-dscp 0x30

# 4) data path (L3 и L4!) — ICMP недостаточно
ping -I w522a -c 3 192.168.0.1                       # ok — ещё ни о чём не говорит
curl -4 --interface w522a -sS -o /dev/null -w '%{http_code}\n' --max-time 10 http://example.com/   # 200
python3 -c "import socket; s=socket.socket(); s.setsockopt(socket.SOL_SOCKET,25,b'w522a\0'); s.settimeout(4); s.connect(('192.168.0.1',80)); print('TCP via w522a: OK')"

# 5) failover: выдернуть eth0 (или admin-down) и пинговать/TCP-колоть .102 с LAN-хоста
ip link set eth0 down    # на боксе; кабель — реальный тест
# ... 10-секундный покер ICMP+TCP:22 к 192.168.0.102 с LAN-хоста: должен быть True/True
ip link set eth0 up; networkctl renew eth0

# 6) watchdog: посмотреть журнал (пусто = ни одного клина с загрузки)
cat /root/w5watch.log
```

## 9. Диагностика: маркеры в dmesg/kmsg

| Маркер | Значение |
|---|---|
| `w1b: start (12min budget)` | юнит стартовал |
| `w1b: tryN rebind (devs=N)` | SDIO-шина пуста → ре-энумерация (норма на тёплом ребуте) |
| `w1b: tryN bus-ok (devs=7)` | чип виден на шине |
| `w1b: tryN insmod rc=0` | драйвер загружен |
| `w1b: SUCCESS w522a up (tries=N)` | интерфейс создан |
| `W522A: scan-before-connect: direct attach` | wpa начал подключение |
| `W522A: auth-rx ... status=0` | аутентификация ок |
| `W522A: change-station ... authorized=1` | ассоциация+авторизация |
| `W522A: TX ADDBA-Req ... / addba-rsp ... status=0` | агрегация согласована |
| `W522A: STA TX A-MPDU deferred by settle gate (8000ms)` | норма первых 8с |
| `W522A: cfg(sta): txaggr_sta=1 ...` | итоговая конфигурация драйвера |
| `w5w: wedge detected -> bounce #N` | watchdog вылечил клин чипа |
| (ничего из этого, а TCP мёртв) | см. §4.1 — проверь mangle-правило |

Сигнатура клина (§4.2): ICMP 0/N к .1 через w522a + `ip neigh` FAILED + tcpdump на
w522a не видит НИ ОДНОГО входящего кадра (даже маячков) при COMPLETED-ассоциации.

## 10. Ограничения (известные, задокументированные)

- (Историческое, до cfg_txaggr=0) Upload ~16 МБ+ подряд через wifi → клин → самолечение
  ~3 мин (w5watch). С `cfg_txaggr=0` клин не воспроизводится (96 МБ TX протестировано);
  watchdog остаётся страховкой.
- IPv6 — только link-local (ip6-правило добавлено, не проверено).
- Параметры insmod менять — только в w1-bringup.sh + ребут (см. §7.3).
- Конфиги драйвера живут в **`/etc/aml-wifi/`** (`aml_wifi_drv_cfg_{0,ap,sta,monitor}.conf`,
  формат `key=value`, эффект при следующем insmod); в `/lib/firmware/aml/` — только RF-таблицы.
  Рычаг против клина §4.2 — `cfg_txaggr=0` в sta.conf (выключить TX A-MPDU): **проверен и
  включён по умолчанию** (boot #7 + t11: 96 МБ TX без клина; upload 32-40 Мбит/с, download
  ~11.8 Мбит/с не изменился).

## 11. Ссылки

- Патч хост-части: `w522a-host-bringup.patch` (рядом с этим файлом; после применения патча
  этот гайд коммитится в репо: `driver/local_ap_scripts/host_sta/W522A-WIFI-BRINGUP.md`)
- Полная история расследований: `driver/CHANGELOG.md` в репо драйвера (/root/w522a) —
  включая записи RUN #4–#6 от 2026-11-30
- Юниты диагностики: `w1-netconsole.service` (UDP kmsg-стрим на хост отладки)
