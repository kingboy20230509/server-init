#!/usr/bin/env bash
set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

fail() {
    printf '%s\n' "$1" >&2
    exit 1
}
report_failure() {
    printf '安装引导失败（第 %s 行，退出码 %s）。\n' "$1" "$2" >&2
    exit "$2"
}
trap 'report_failure "$LINENO" "$?"' ERR

[[ "$(uname -s)" == Linux && -r /etc/os-release ]] || fail '仅支持 Debian 和 Ubuntu。'
# shellcheck disable=SC1091
. /etc/os-release
case "${ID:-}" in
    debian|ubuntu) ;;
    *) fail '仅支持 Debian 和 Ubuntu。' ;;
esac
[[ "$EUID" -eq 0 ]] || fail '请以 root 身份运行，或用 sudo bash 执行下载的脚本。'
[[ -t 0 ]] || fail '请在交互式终端运行。'
[[ $# -eq 0 ]] || fail '请直接执行此脚本，无需传入参数。'

repo_url=https://github.com/kingboy20230509/server-init.git
install_dir=/opt/server-init
[[ ! -L "$install_dir" ]] || fail "安装目录为符号链接，请检查 $install_dir。"

if ! command -v git >/dev/null || [[ ! -s /etc/ssl/certs/ca-certificates.crt ]]; then
    printf '安装 Git 和 CA 证书。\n'
    apt-get update
    apt-get install --no-remove -y git ca-certificates
fi

if [[ -d "$install_dir/.git" ]]; then
    origin_url=$(git -C "$install_dir" remote get-url origin)
    [[ "${origin_url%.git}" == "${repo_url%.git}" ]] ||
        fail "目录 $install_dir 指向其他 Git 仓库。"
    current_branch=$(git -C "$install_dir" symbolic-ref --quiet --short HEAD) ||
        fail "请先将 $install_dir 切换到 main 分支。"
    [[ "$current_branch" == main ]] || fail "请先将 $install_dir 切换到 main 分支。"
    tracked_changes=$(git -C "$install_dir" status --porcelain --untracked-files=no)
    [[ -z "$tracked_changes" ]] || fail "目录 $install_dir 有未提交的文件改动，请先保存。"
    printf '更新已有的 server-init 仓库。\n'
    git -C "$install_dir" pull --ff-only origin main
    local_commit=$(git -C "$install_dir" rev-parse HEAD)
    remote_commit=$(git -C "$install_dir" rev-parse FETCH_HEAD)
    [[ "$local_commit" == "$remote_commit" ]] ||
        fail "目录 $install_dir 有尚未发布的提交，请先处理。"
else
    printf '克隆 server-init 仓库。\n'
    git clone --depth 1 --branch main "$repo_url" "$install_dir"
fi

exec bash "$install_dir/install.sh"
