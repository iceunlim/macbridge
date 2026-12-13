#!/usr/bin/env bash
# 把发布包里的 Linux 客户端装进当前用户目录。不使用 sudo。
# 在解压后的 macbridge-linux_*.tar.gz 根目录执行：bash install.sh
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ext_id="macbridge@iceunlim.github.io"
bin_src="${here}/macbridge-linux"
unit_src="${here}/macbridge-linux.service"
ext_src="${here}/gnome-extension/${ext_id}"

bin_dest="${HOME}/.local/bin/macbridge-linux"
unit_dest="${HOME}/.config/systemd/user/macbridge-linux.service"
ext_dest="${HOME}/.local/share/gnome-shell/extensions/${ext_id}"
config_dir="${HOME}/.config/macbridge"

usage() {
  cat <<'EOF'
用法 / Usage:
  bash install.sh              安装到当前用户并启动
  bash install.sh --uninstall  停止服务并删除程序，保留 ~/.config/macbridge
  bash install.sh --uninstall --purge
                               同时删除 ~/.config/macbridge

Installs into the current user account. Does not use sudo.
EOF
}

uninstall=0
purge=0
while [[ $# -gt 0 ]]; do
  case "$1" in
    --uninstall) uninstall=1 ;;
    --purge) purge=1 ;;
    -h|--help) usage; exit 0 ;;
    *)
      echo "未知参数 / unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

if [[ "${purge}" -eq 1 && "${uninstall}" -eq 0 ]]; then
  echo "--purge 需要和 --uninstall 一起用 / --purge requires --uninstall" >&2
  exit 1
fi

if [[ "${uninstall}" -eq 1 ]]; then
  systemctl --user disable --now macbridge-linux.service >/dev/null 2>&1 || true
  gnome-extensions disable "${ext_id}" >/dev/null 2>&1 || true
  rm -f "${bin_dest}"
  rm -f "${unit_dest}"
  rm -rf "${ext_dest}"
  systemctl --user daemon-reload >/dev/null 2>&1 || true
  if [[ "${purge}" -eq 1 ]]; then
    rm -rf "${config_dir}"
    echo "已卸载，并删除了配置目录。"
    echo "Uninstalled, including ${config_dir}."
  else
    echo "已卸载。配置仍保留在 ${config_dir}。"
    echo "Uninstalled. Configuration remains in ${config_dir}."
  fi
  exit 0
fi

if [[ ! -f "${bin_src}" || ! -f "${unit_src}" || ! -d "${ext_src}" ]]; then
  echo "请在解压后的安装包目录里运行本脚本。需要 macbridge-linux、macbridge-linux.service 和 gnome-extension/${ext_id}。" >&2
  echo "Run this script from the extracted archive. Required: macbridge-linux, macbridge-linux.service, gnome-extension/${ext_id}." >&2
  exit 1
fi

mkdir -p "${HOME}/.local/bin" "${HOME}/.config/systemd/user" "$(dirname "${ext_dest}")"

install -m 0755 "${bin_src}" "${bin_dest}"

ext_parent="$(dirname "${ext_dest}")"
ext_tmp="$(mktemp -d "${ext_parent}/.macbridge-ext.XXXXXX")"
ext_backup=""
cleanup_ext() {
  rm -rf "${ext_tmp}"
  if [[ -n "${ext_backup}" && -d "${ext_backup}" && ! -d "${ext_dest}" ]]; then
    mv "${ext_backup}" "${ext_dest}"
  fi
}
trap cleanup_ext EXIT
cp -R "${ext_src}/." "${ext_tmp}/"
if [[ -e "${ext_dest}" ]]; then
  ext_backup="${ext_parent}/.macbridge-ext.bak.$$"
  rm -rf "${ext_backup}"
  mv "${ext_dest}" "${ext_backup}"
fi
if ! mv "${ext_tmp}" "${ext_dest}"; then
  echo "安装 GNOME 扩展失败 / failed to install the GNOME extension" >&2
  exit 1
fi
rm -rf "${ext_backup}"
ext_backup=""
trap - EXIT

install -m 0644 "${unit_src}" "${unit_dest}"

gnome-extensions enable "${ext_id}" >/dev/null 2>&1 || true

systemctl --user daemon-reload
if systemctl --user is-active --quiet macbridge-linux.service; then
  systemctl --user restart macbridge-linux.service
else
  systemctl --user enable --now macbridge-linux.service
fi

cat <<'EOF'

安装完成。现在可以删除这个安装目录。
Installed. You can delete this folder.

如果这是 Wayland 上第一次安装 GNOME 扩展，请注销并重新登录。
If this is the first GNOME install on Wayland, log out and log back in.

然后打开「MacBridge 设置」，在局域网里发现 Mac 并配对。
Then open MacBridge Settings to discover and pair with a Mac on the LAN.
EOF
