#!/usr/bin/env bash
set -euo pipefail
report_failure() {
    printf '安装入口失败（install.sh 第 %s 行，退出码 %s）。\n' "$1" "$2" >&2
    exit "$2"
}
trap 'report_failure "$LINENO" "$?"' ERR

project_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
if [[ ! -r "$project_dir/server-init.sh" ]]; then
    printf '缺少 server-init.sh，请获取完整仓库。\n' >&2
    exit 1
fi
exec bash "$project_dir/server-init.sh" "$@"
