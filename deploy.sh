#!/bin/bash
# =====================================================================================
#  ДЭ-2027 (КИМ 09.02.06-1-2027): развёртывание стендов на Proxmox VE / Альт Виртуализация
#  Обёртка над PVE-ASDaC-BASH: скачивает закреплённую версию скрипта и конфигурацию
#  из репозитория, проверяет образы ВМ и запускает развёртывание.
#
#  Запуск на узле PVE (Shell, под root):
#    (r=docent-nv/DE-2027-stands b=main; curl -sfOL "https://raw.githubusercontent.com/$r/$b/deploy.sh" && bash deploy.sh; rm -f deploy.sh)
#
#  Дополнительные аргументы передаются в PVE-ASDaC-BASH.sh, например «тихая» установка
#  10 стендов варианта 1:   bash deploy.sh -var 1 -n 1-10 -si
#
#  Переменные окружения (необязательно):
#    DE27_REPO    репозиторий GitHub        (по умолчанию docent-nv/DE-2027-stands)
#    DE27_BRANCH  ветка                     (по умолчанию main)
#    DE27_IMG     каталог с образами        (по умолчанию /root/de27/images)
#    DE27_MOD234_IMG  ролевые QCOW2 и ISO   (по умолчанию /root/de27/mod234/images)
#    DE27_LOCAL=1 взять файлы из каталога рядом с deploy.sh, а не скачивать
# =====================================================================================

set -u
REPO=${DE27_REPO:-docent-nv/DE-2027-stands}
BRANCH=${DE27_BRANCH:-main}
IMG_DIR=${DE27_IMG:-/root/de27/images}
MOD234_IMG_DIR=${DE27_MOD234_IMG:-/root/de27/mod234/images}
WORK=/root/de27/run
RAW="https://raw.githubusercontent.com/$REPO/$BRANCH"

c_ok=$'\e[1;32m'; c_err=$'\e[1;31m'; c_warn=$'\e[1;33m'; c_info=$'\e[1;36m'; c_0=$'\e[m'
ok()   { echo "${c_ok}[OK]${c_0} $*"; }
warn() { echo "${c_warn}[!]${c_0} $*"; }
err()  { echo "${c_err}[ОШИБКА]${c_0} $*" >&2; }
info() { echo "${c_info}[i]${c_0} $*"; }

[[ $EUID -eq 0 ]] || { err "запустите от имени root (Shell узла Proxmox)"; exit 1; }
command -v pvesh >/dev/null && command -v qm >/dev/null || { err "это не узел Proxmox VE / Альт Виртуализации (нет pvesh/qm)"; exit 1; }

SRC_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
mkdir -p "$WORK/configs" "$IMG_DIR" || exit 1
cd "$WORK" || exit 1

# ---------- 1. Получение скрипта и конфигурации ----------
if [[ ${DE27_LOCAL:-0} == 1 && -f "$SRC_DIR/PVE-ASDaC-BASH.sh" ]]; then
    cp -f "$SRC_DIR/PVE-ASDaC-BASH.sh" "$WORK/" && cp -f "$SRC_DIR/configs/de27.conf" "$WORK/configs/" || exit 1
    ok "Файлы взяты из локального каталога $SRC_DIR"
else
    info "Скачивание из $RAW"
    for f in PVE-ASDaC-BASH.sh configs/de27.conf; do
        curl -sfL --retry 3 -o "$WORK/$f" "$RAW/$f" || { err "не удалось скачать $RAW/$f (проверьте Интернет, DNS и что репозиторий публичный)"; exit 1; }
    done
    ok "Скрипт и конфигурация скачаны в $WORK"
fi
chmod +x "$WORK/PVE-ASDaC-BASH.sh"

# При переопределении каталога меняем только пути в рабочей копии конфигурации.
replace_image_dir() {
    local original=$1 replacement=${2%/}
    [[ $original == "$replacement" ]] && return 0
    replacement=${replacement//\\/\\\\}
    replacement=${replacement//&/\\&}
    replacement=${replacement//#/\\#}
    sed -i "s#${original}/#$replacement/#g" "$WORK/configs/de27.conf"
}
replace_image_dir /root/de27/images "$IMG_DIR" || exit 1
replace_image_dir /root/de27/mod234/images "$MOD234_IMG_DIR" || exit 1

# ---------- 2. Проверка образов ----------
declare -A NEED=(
    [Alt-SRV_11.1.qcow2]='Альт Сервер 11.1 (ISP, HQ-SRV, BR-SRV и BR-FW в варианте 2)'
    [Alt-WS_11.2.qcow2]='Альт Рабочая станция 11.2 (HQ-CLI)'
    [EcoRouterOS.qcow2]='EcoRouterOS Pesto (HQ-RTR, BR-RTR)'
    [NGFW.qcow2]='Ideco NGFW v23 (BR-FW)'
)
variant=
check_images=true
args=("$@")
for ((i=0; i<${#args[@]}; i++)); do
    case "${args[i]}" in
        -var|--set-var-num) variant=${args[++i]:-} ;;
        -sh|--show-config|-h|--help) check_images=false ;;
    esac
done

required=()
image_dir=$IMG_DIR
if $check_images; then
    case "$variant" in
        1|2)
            required=(Alt-SRV_11.1.qcow2 Alt-WS_11.2.qcow2 EcoRouterOS.qcow2)
            [[ $variant == 1 ]] && required+=(NGFW.qcow2)
            ;;
        3|4)
            image_dir=$MOD234_IMG_DIR
            required=(ISP.qcow2 HQ-SRV.qcow2 BR-SRV.qcow2 HQ-CLI.qcow2 HQ-RTR.qcow2 BR-RTR.qcow2)
            if [[ $variant == 3 ]]; then
                required+=(BR-FW-Ideco.qcow2)
            else
                required+=(BR-FW.qcow2)
            fi
            required+=(Additional.iso CyberBackup_19_64-bit.iso)
            ;;
    esac
fi

if (( ${#required[@]} )); then
    echo; info "Проверка образов в $image_dir"
fi
missing=0
for f in "${required[@]}"; do
    p="$image_dir/$f"
    if [[ ! -f "$p" || ! -r "$p" || ! -s "$p" ]]; then
        warn "недоступен или пуст файл ${c_warn}$f${c_0}${NEED[$f]:+ — ${NEED[$f]}}"
        ((missing++)); continue
    fi
    size=$(du -h --apparent-size "$p" | cut -f1)
    if [[ $f == *.iso ]]; then
        ok "$f  ($size)"
        continue
    fi
    # Формат и размер берём с верхнего уровня JSON qemu-img.
    read -r fmt vsz < <(qemu-img info --output=json "$p" 2>/dev/null \
        | python3 -c 'import json,sys; j=json.load(sys.stdin); print(j.get("format","?"), j.get("virtual-size",0))' 2>/dev/null)
    vsz=${vsz:-0}
    [[ $fmt == qcow2 ]] || { err "$f: формат «${fmt:-не определён}», ожидается qcow2"; ((missing++)); continue; }
    ok "$f  (${size} на диске, виртуальный размер $((vsz/1024/1024/1024)) ГБ)"
done
if (( ${#required[@]} )) && [[ -f "$image_dir/images.sha256" ]]; then
    checksums=$(awk '
        BEGIN { for (i = 2; i < ARGC; i++) { wanted[ARGV[i]] = 1; delete ARGV[i] } }
        { name = substr($0, 67); if (name in wanted) print }
    ' "$image_dir/images.sha256" "${required[@]}")
    if [[ -n $checksums ]]; then
        info "Сверка контрольных сумм по $image_dir/images.sha256"
        (cd "$image_dir" && sha256sum -c --quiet <<<"$checksums") && ok "контрольные суммы совпадают" || warn "есть несовпадения контрольных сумм — образ мог скопироваться с ошибкой"
    fi
fi
if (( missing )); then
    echo
    warn "Отсутствуют или повреждены образы: $missing."
    [[ $variant == 3 || $variant == 4 ]] && exit 1
    read -r -p "Продолжить всё равно? [y/N]: " a </dev/tty; [[ $a =~ ^[yYдД]$ ]] || exit 1
fi

# ---------- 3. Ресурсы узла ----------
mem_gb=$(awk '/MemTotal/{printf "%d", $2/1024/1024}' /proc/meminfo)
info "ОЗУ узла: ${mem_gb} ГиБ. На стенд выделяется 25 ГиБ (варианты 1 и 3) или 20 ГиБ (варианты 2 и 4)."

# ---------- 4. Запуск PVE-ASDaC-BASH ----------
echo; info "Запуск: ./PVE-ASDaC-BASH.sh -c configs/de27.conf -z $*"
echo
exec ./PVE-ASDaC-BASH.sh -c configs/de27.conf -z "$@"
