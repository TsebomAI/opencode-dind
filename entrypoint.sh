#!/usr/bin/env bash
# Entrypoint контейнера opencode-dind.
#
# 1) проверяет, что работаем от непривилегированного пользователя;
# 2) чистит устаревшее состояние (named volumes переживают перезапуск);
# 3) запускает rootless dockerd от пользователя opencode в фоне;
# 4) ждёт появления сокета $XDG_RUNTIME_DIR/docker.sock;
# 5) exec-ит команду контейнера (по умолчанию: sleep infinity).
set -euo pipefail

if [ "$(id -u)" = "0" ]; then
	echo "[entrypoint] ОШИБКА: контейнер должен работать от непривилегированного пользователя (uid 1000)." >&2
	echo "[entrypoint] Проверьте 'user: \"1000:1000\"' в docker-compose.yml." >&2
	exit 1
fi

export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/1000}"
export HOME="${HOME:-/home/opencode}"
export DOCKER_HOST="${DOCKER_HOST:-unix://$XDG_RUNTIME_DIR/docker.sock}"

mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR" 2>/dev/null || true

# Сокет демона и state-директории rootlesskit переживают перезапуск контейнера
# (лежат на volume opencode-runtime) — удаляем, чтобы демон стартовал начисто.
rm -f "$XDG_RUNTIME_DIR/docker.sock"
rm -rf "$XDG_RUNTIME_DIR/dockerd-rootless" "$XDG_RUNTIME_DIR/containerd-rootless"

log="$XDG_RUNTIME_DIR/dockerd.log"
: > "$log"

if ! docker info >/dev/null 2>&1; then
	echo "[entrypoint] запускаю rootless dockerd (лог: $log) ..."
	# --host задаём явно: сокет должен лежать там, где его ждёт OpenCode.
	dockerd-rootless.sh --host="unix://$XDG_RUNTIME_DIR/docker.sock" >>"$log" 2>&1 &
	dockerd_pid=$!
	for _ in $(seq 1 60); do
		if docker info >/dev/null 2>&1; then
			echo "[entrypoint] dockerd готов: $DOCKER_HOST"
			break
		fi
		if ! kill -0 "$dockerd_pid" 2>/dev/null; then
			echo "[entrypoint] ОШИБКА: dockerd завершился. Последние строки лога:" >&2
			tail -n 40 "$log" >&2
			exit 1
		fi
		sleep 1
	done
	if ! docker info >/dev/null 2>&1; then
		echo "[entrypoint] ОШИБКА: сокет не появился за 60 секунд. Последние строки лога:" >&2
		tail -n 40 "$log" >&2
		exit 1
	fi
fi

exec "$@"