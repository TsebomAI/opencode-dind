#!/usr/bin/env bash
# Проверка хоста (read-only) для запуска opencode-dind.
# Ничего не меняет — только печатает результаты и рекомендации.
set -u

OK="  [ OK ]"
WARN=" [WARN]"
FAIL=" [FAIL]"
INFO=" [INFO]"

echo "== Проверка хоста для opencode-dind =="

# 1) user namespaces: user.max_user_namespaces > 0
if [ -r /proc/sys/user/max_user_namespaces ]; then
	v="$(cat /proc/sys/user/max_user_namespaces)"
	case "$v" in
		''|*[!0-9]*) printf '%s user.max_user_namespaces: неожиданное значение "%s"\n' "$WARN" "$v" ;;
		0) printf '%s user.max_user_namespaces = 0 — user namespaces отключены.\n     Исправление: sudo sysctl user.max_user_namespaces=28633\n' "$FAIL" ;;
		*) printf '%s user.max_user_namespaces = %s\n' "$OK" "$v" ;;
	esac
else
	printf '%s user.max_user_namespaces: файл не найден (старое ядро?)\n' "$WARN"
fi

# 2) патч Debian/Ubuntu: kernel.unprivileged_userns_clone = 1
if [ -r /proc/sys/kernel/unprivileged_userns_clone ]; then
	v="$(cat /proc/sys/kernel/unprivileged_userns_clone)"
	if [ "$v" = "1" ]; then
		printf '%s kernel.unprivileged_userns_clone = 1\n' "$OK"
	else
		printf '%s kernel.unprivileged_userns_clone = %s — должно быть 1.\n     Исправление: echo "kernel.unprivileged_userns_clone=1" | sudo tee /etc/sysctl.d/99-userns.conf && sudo sysctl --system\n' "$FAIL" "$v"
	fi
fi

# 3) AppArmor-ограничение на непривилегированные userns (Ubuntu 23.10+/24.04/26.04).
#    Для opencode-dind оно НЕ мешает, если загружен профиль rootless-dind
#    (у него есть правило "userns,"), поэтому sysctl=1 здесь не FAIL.
PROFILE_LOADED=0
if command -v aa-status >/dev/null 2>&1 && aa-status 2>/dev/null | grep -q 'rootless-dind'; then
	PROFILE_LOADED=1
fi
if [ -r /proc/sys/kernel/apparmor_restrict_unprivileged_userns ]; then
	v="$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns)"
	if [ "$v" = "0" ]; then
		printf '%s kernel.apparmor_restrict_unprivileged_userns = 0 (не ограничивает)\n' "$OK"
	elif [ "$PROFILE_LOADED" = "1" ]; then
		printf '%s kernel.apparmor_restrict_unprivileged_userns = 1, но профиль rootless-dind загружен — ок\n' "$OK"
	else
		printf '%s kernel.apparmor_restrict_unprivileged_userns = %s — AppArmor ограничивает\n     непривилегированные user namespaces (ошибка "fork/exec /proc/self/exe:\n     operation not permitted").\n     Исправление: sudo ./apparmor/install.sh (загрузить профиль rootless-dind)\n     либо общесистемно: echo "kernel.apparmor_restrict_unprivileged_userns=0" | sudo tee /etc/sysctl.d/99-userns.conf && sudo sysctl --system\n' "$FAIL" "$v"
	fi
fi

# 3b) Ubuntu 26.04: дополнительный sysctl hardening (информационно)
if [ -r /proc/sys/kernel/apparmor_restrict_unprivileged_unconfined ]; then
	v="$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_unconfined)"
	if [ "$v" = "0" ]; then
		printf '%s kernel.apparmor_restrict_unprivileged_unconfined = 0\n' "$OK"
	else
		printf '%s kernel.apparmor_restrict_unprivileged_unconfined = %s (Ubuntu 26.04; при загруженном\n     профиле rootless-dind не мешает)\n' "$INFO" "$v"
	fi
fi

# 4) Устройства для непривилегированного контейнера (см. devices: в compose)
for d in /dev/net/tun /dev/fuse; do
	if [ -e "$d" ]; then
		printf '%s %s присутствует\n' "$OK" "$d"
	else
		printf '%s %s отсутствует.\n     Исправление: sudo modprobe %s\n' "$FAIL" "$d" "$([ "$d" = /dev/net/tun ] && echo tun || echo fuse)"
	fi
done

# 5) AppArmor-отказы в dmesg (если доступно)
if dmesg 2>/dev/null | grep -qiE 'apparmor="DENIED".*(userns|namespace|rootless-dind)'; then
	printf '%s в dmesg найдены AppArmor-отказы, связанные с namespaces/профилем\n' "$WARN"
fi

# 6) Docker daemon на хосте
if command -v docker >/dev/null 2>&1; then
	if docker info >/dev/null 2>&1; then
		printf '%s docker daemon хоста доступен\n' "$OK"
	else
		printf '%s docker CLI есть, но daemon недоступен или нет прав на доступ\n' "$WARN"
	fi
else
	printf '%s docker не найден\n' "$FAIL"
fi

echo "== Готово =="