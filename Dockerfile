# opencode-dind: OpenCode + rootless Docker Engine в одном непривилегированном контейнере.
#
# Архитектура:
#   Ubuntu 24.04 (хост)
#     └── Docker Engine (хост)
#           └── opencode-dind (ЭТОТ контейнер, user 1000:1000, БЕЗ privileged)
#                 ├── OpenCode CLI          (пользователь opencode)
#                 └── RootlessKit → dockerd (пользователь opencode, свой сокет
#                                         /run/user/1000/docker.sock)
#                       └── тестовые контейнеры (тоже от uid 1000)
#
# Все процессы — от непривилегированного пользователя opencode (uid/gid 1000).
# root/sudo в контейнере нет. Сокет хостового docker НЕ монтируется.

FROM ubuntu:24.04

ENV DEBIAN_FRONTEND=noninteractive

# 1) Docker Engine + компоненты rootless-режима из официального репозитория Docker.
#    Пакеты dockerd/runc/containerd устанавливаются, но НЕ запускаются от root:
#    демон стартует от пользователя opencode через dockerd-rootless.sh (entrypoint.sh).
#    Сначала bootstrap (curl), т.к. в базовом ubuntu его нет.
RUN apt-get update \
    && apt-get install -y --no-install-recommends ca-certificates curl \
    && rm -rf /var/lib/apt/lists/* \
    && install -m 0755 -d /etc/apt/keyrings \
    && curl -fsSL https://download.docker.com/linux/ubuntu/gpg -o /etc/apt/keyrings/docker.asc \
    && chmod a+r /etc/apt/keyrings/docker.asc \
    && echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu noble stable" \
        > /etc/apt/sources.list.d/docker.list \
    && apt-get update \
    && apt-get install -y --no-install-recommends \
        git ripgrep \
        docker-ce docker-ce-cli containerd.io \
        docker-buildx-plugin docker-compose-plugin \
        docker-ce-rootless-extras slirp4netns uidmap \
        fuse-overlayfs iproute2 \
    && rm -rf /var/lib/apt/lists/*

# 2) Пользователь opencode (uid/gid 1000) + subordinate id для rootless-режима.
#    ВАЖНО: базовый образ ubuntu:24.04 уже содержит пользователя "ubuntu"
#    с uid/gid 1000 и записи ubuntu:100000:65536 в /etc/subuid и /etc/subgid.
#    Переименовываем его в opencode (uid/gid и диапазоны сохраняются),
#    а на случай будущего базового образа без этого пользователя —
#    создаём с нуля.
RUN set -eux; \
    if id ubuntu >/dev/null 2>&1; then \
        usermod -l opencode ubuntu; \
        groupmod -n opencode "$(id -gn opencode)"; \
        usermod -d /home/opencode -m opencode; \
        sed -i 's/^ubuntu:/opencode:/' /etc/subuid /etc/subgid; \
    else \
        getent group 1000 >/dev/null 2>&1 || groupadd --gid 1000 opencode; \
        useradd --uid 1000 --gid 1000 --create-home --shell /bin/bash opencode; \
        echo "opencode:100000:65536" >> /etc/subuid; \
        echo "opencode:100000:65536" >> /etc/subgid; \
    fi; \
    chsh -s /bin/bash opencode; \
    mkdir -p /run/user/1000 /home/opencode/projects \
        /home/opencode/.config /home/opencode/.local/share; \
    chown -R 1000:1000 /run/user/1000 /home/opencode

# 3) OpenCode CLI — официальный инсталлятор, ставит бинарник в
#    /home/opencode/.opencode/bin (работает от непривилегированного пользователя).
USER opencode
ENV HOME=/home/opencode \
    XDG_RUNTIME_DIR=/run/user/1000 \
    DOCKER_HOST=unix:///run/user/1000/docker.sock \
    PATH=/home/opencode/.opencode/bin:$PATH
RUN curl -fsSL https://opencode.ai/install | bash -s -- --no-modify-path \
    && opencode --version

# 4) Entrypoint: чистит устаревшее состояние, поднимает rootless dockerd,
#    ждёт сокет и исполняет команду контейнера.
#    (chmod требует root — возвращаемся к root'у только на время слоя.)
USER root
COPY entrypoint.sh /usr/local/bin/entrypoint.sh
RUN chmod 0755 /usr/local/bin/entrypoint.sh

USER opencode

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
CMD ["sleep", "infinity"]