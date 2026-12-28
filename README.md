# opencode-dind — OpenCode + rootless Docker в одном непривилегированном контейнере

Локальная AI-разработка с контролируемой изоляцией: OpenCode работает от
непривилегированного пользователя `opencode`, а тестовые контейнеры запускает
**собственный rootless Docker Engine** — без privileged, без root/sudo, без
доступа к docker'у хоста.

## Архитектура

```
Ubuntu 24.04 (хост)
└── Docker Engine (хост)
    └── opencode-dind (контейнер, user 1000:1000, БЕЗ privileged)
        ├── OpenCode CLI                       ← от пользователя opencode
        └── RootlessKit → dockerd-rootless.sh  ← от пользователя opencode
            └── сокет /run/user/1000/docker.sock
                └── тестовые контейнеры        ← тоже от uid 1000
```

| Параметр | Значение |
|---|---|
| Пользователь OpenCode | `opencode` (uid/gid 1000) |
| Docker daemon | rootless (rootlesskit + slirp4netns), от `opencode` |
| Docker socket | `/run/user/1000/docker.sock` (volume `opencode-runtime`) |
| `privileged` | **false** (и `cap_add` нет вообще) |
| Сокет хостового docker | **не монтируется** |
| AppArmor | отдельный профиль `rootless-dind` (`apparmor/`) |
| Seccomp | отдельный профиль `seccomp/opencode-dind.json` |
| Capabilities | минимально необходимые: ни одной (см. «Почему без caps») |
| Проекты | только выделенная директория `/home/opencode/projects` (volume) |
| root/sudo в контейнере | отсутствуют |

Удаление тестового контейнера (или всего `opencode-dind`) затрагивает только
его собственное окружение: данные внутреннего демона лежат в именованном
volume `opencode-data`, другие контейнеры хоста не затронуты.

## Почему без privileged, но с двумя профилями

Непривилегированный контейнер упирается в два дефолтных ограничения Docker:

1. **Seccomp**: в дефолтном профиле Docker вызовы namespaces
   (`unshare`, `clone`, `clone3`, `setns`) и монтирования (`mount`,
   `pivot_root`, `move_mount`, …) разрешены **только при CAP_SYS_ADMIN**.
   Без capabilities они падают в `defaultAction: ERRNO` → rootlesskit не может
   создать user namespace.
   → Наш профиль `seccomp/opencode-dind.json` = официальный дефолтный
   профиль + одно правило в начале: эти вызовы разрешены безусловно.
   Остальные ~300 syscall'ов остаются под старым контролем (например, `bpf`
   по-прежнему только с CAP_SYS_ADMIN).

2. **AppArmor** (Ubuntu 23.10+/24.04/26.04): при
   `kernel.apparmor_restrict_unprivileged_userns=1` unconfined-процесс
   попадает в спецпрофиль `unprivileged_userns`, запрещающий capabilities —
   rootlesskit падает с `fork/exec /proc/self/exe: operation not permitted`.
   → Наш профиль `apparmor/rootless-dind` = официальный `docker-default`
   (moby/profiles) + правила `userns,`, `mount,` и запись в
   `/proc/sys/net/**`. Точечный: систему не ослабляет, sysctl трогать не нужно.

Плюс два устройства, которые при `privileged` выдались бы неявно
(`devices:` в compose):

- `/dev/net/tun` — нужен slirp4netns для создания сети внутри namespace;
- `/dev/fuse` — нужен fuse-overlayfs для хранилища внутреннего dockerd.

Без CAP_NET_ADMIN сам контейнер tun-интерфейс создать не может — устройство
используется только внутри собственного netns rootlesskit.

**Почему ни одной capability:** rootlesskit сам создаёт user/mount/net
namespace'ы (для непривилегированного процесса это законно), а внутри этих
namespace'ов процессы уже имеют полный набор caps *своего* namespace.
Кап хоста не нужны.

## Требования к хосту

- Ubuntu 24.04 (или новее), AppArmor включён;
- Docker Engine на хосте;
- `./check-host.sh` — read-only проверка всех требований.

## Быстрый старт

```bash
git clone https://github.com/TsebomAI/opencode-dind.git
cd opencode-dind

# 1. один раз: загрузить AppArmor-профиль на хост
sudo ./apparmor/install.sh

# 2. собрать и запустить
docker compose up -d --build

# 3. проверить
docker compose ps                                  # health: healthy
docker compose exec opencode-dind id               # uid=1000(opencode)
docker compose exec opencode-dind cat /proc/1/attr/current   # rootless-dind
docker compose exec opencode-dind docker info      # демон rootless живой
docker compose exec opencode-dind opencode --version
```

## Работа с OpenCode

```bash
# интерактивная сессия TUI в выделенной директории проектов
docker compose exec opencode-dind bash
cd ~/projects
opencode

# авторизация (один раз; сохранится в volume opencode-config)
opencode auth login
```

Переменные `DOCKER_HOST`, `XDG_RUNTIME_DIR` и `PATH` уже настроены в образе —
OpenCode и любые shell-команды внутри видят внутренний демон.

## Тестовые контейнеры от имени opencode

Внутренний демон по умолчанию пытается запускать контейнеры от root'а *внутри
своего* namespace. Чтобы процесс во внутреннем контейнере был именно
непривилегированным (uid 1000, как и всё остальное):

```bash
docker compose exec opencode-dind docker run --rm --user 1000:1000 alpine id
# uid=1000 gid=1000

docker compose exec opencode-dind docker run --rm --user 1000:1000 \
  -v opencode-projects:/work alpine sh -c 'cd /work && echo hi > test.txt && cat test.txt'
```

Диапазоны uid из `/etc/subuid`/`/etc/subgid` (100000–165535) позволяют
внутренним контейнерам работать под любым uid без root-прав.

## Соседние контейнеры и сокет

Сокет внутреннего демона лежит на volume `opencode-runtime` — другой контейнер
хоста может получить к нему доступ **только если вы сами** смонтируете этот
volume (намеренно не делаем):

```yaml
volumes:
  - opencode-runtime:/run/user/1000   # явный осознанный шаг
```

По умолчанию docker хоста и docker из `opencode-dind` полностью раздельны.

## Что сохранится между перезапусками

| Volume | Содержимое |
|---|---|
| `opencode-data` | образы/контейнеры внутреннего демона, состояние OpenCode |
| `opencode-runtime` | сокет демона, state rootlesskit |
| `opencode-projects` | ваши проекты |
| `opencode-config` | конфиг и авторизация OpenCode |

`docker compose down` (без `-v`) ничего не теряет; entrypoint при старте
чистит устаревший сокет и state rootlesskit.

## Ограничения (осознанные)

- **Нет cgroup-лимитов** для тестовых контейнеров: хост не делегирует
  cgroup'ы в контейнер, внутренний dockerd работает без ограничений
  ресурсов (для dev-задач этого достаточно).
- **Порты не публикуются** на хост: внутренние контейнеры изолированы
  (при желании добавьте `ports:` или `network_mode` осознанно).
- seccomp-профиль разрешает namespace/mount-вызовы **всем процессам
  контейнера** — это цена работы rootless-в-контейнере без privileged;
  остальные syscall'ы под стандартным контролем.

## Устранение неполадок

```bash
./check-host.sh                                   # диагностика хоста
docker compose logs opencode-dind                 # лог entrypoint
docker compose exec opencode-dind cat /run/user/1000/dockerd.log   # лог демона
sudo dmesg | grep -i 'DENIED.*rootless-dind'      # AppArmor-отказы
docker inspect opencode-dind --format '{{.AppArmorProfile}} {{.HostConfig.SecurityOpt}}'
```

Типичные ошибки:

| Симптом | Причина / фикс |
|---|---|
| `fork/exec /proc/self/exe: operation not permitted` | профиль AppArmor не загружен: `sudo ./apparmor/install.sh` |
| `operation not permitted` на `unshare`/`clone` | seccomp-профиль не применился: проверьте `security_opt` и что файл `seccomp/opencode-dind.json` на месте |
| `failed to create tap device` / ошибки slirp4netns | нет `/dev/net/tun`: `sudo modprobe tun` |
| ошибки хранилища (overlay) | нет `/dev/fuse`: `sudo modprobe fuse`; либо dockerd откатился на vfs |
| `unconfined` в `/proc/1/attr/current` | профиль не загружен или старый баг moby#38075 (исправлен в 2026) — обновите docker |
| контейнер сразу exiting | `docker compose logs`: entrypoint печатает хвост `dockerd.log` |