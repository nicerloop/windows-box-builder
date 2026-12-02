#!/bin/sh
set -e

if [ "${CRON_LOG:-0}" = "1" ]; then
	CRON_LOG_FILE="$(mktemp "${TMPDIR:-/tmp}/$(basename "$0").log.XXXXXX")" || exit 1
	# Preserve the real stdout/stderr so cron still sees failures.
	exec 3>&1 4>&2
	cleanup() {
		rc=$?
		exec 1>&3 2>&4
		if [ "$rc" -ne 0 ] && [ -f "$CRON_LOG_FILE" ]; then
			printf '\n=== %s failed with exit code %d ===\n' "$0" "$rc" >&2
			cat "$CRON_LOG_FILE" >&2
		fi
		rm -f -- "$CRON_LOG_FILE"
		exit "$rc"
	}
	trap 'cleanup' EXIT
	exec >"$CRON_LOG_FILE" 2>&1
fi

winget_package_path() {
	package=${1:?}
	package_path="$(echo "$package" | cut -c1 | tr '[:upper:]' '[:lower:]')/$(echo "$package" | tr '.' '/')"
	echo "${package_path}"
}

winget_package_versions() {
	package=${1:?}
	path=$(winget_package_path "${package}")
	curl -fsSL "https://api.github.com/repos/microsoft/winget-pkgs/contents/manifests/${path}" 2>/dev/null |
		grep \"name\": |
		cut -d '"' -f 4 |
		grep -E "^[0-9]+(\.[0-9]+)*$"
}

winget_package_date() {
	package=${1:?}
	version=${2:-$(
		winget_package_versions "${package}" |
			sort -V |
			tail -n 1
	)}
	path=$(winget_package_path "${package}")
	curl -fsSL "https://api.github.com/repos/microsoft/winget-pkgs/commits?path=manifests/${path}/${version}/${package}.yaml&per_page=1" 2>/dev/null |
		grep '"date":' |
		head -n 1 |
		cut -d '"' -f 4
}

date_epoch() {
	date=${1}
	test -z "$date" && return
	date -j -u -f "%Y-%m-%dT%H:%M:%S" "${date}" +"%s" 2>/dev/null
}

epoch_date() {
	epoch=${1:?}
	date -j -u -f "%s" "${epoch}" +"%Y-%m-%dT%H:%M:%S" 2>/dev/null
}

vagrant_box_path() {
	box=${1:?}
	echo "$box" | sed -e 's|/|-VAGRANTSLASH-|g'
}

vagrant_home=${VAGRANT_HOME:-$HOME/.vagrant.d}

vagrant_box_versions() {
	box=${1:?}
	path=$(vagrant_box_path "${box}")
	find "$vagrant_home/boxes/${path}/" -type d -mindepth 1 -maxdepth 1 -print0 2>/dev/null |
		xargs -0 -n 1 basename
}

vagrant_box_epoch() {
	box=${1:?}
	version=${2:-$(
		vagrant_box_versions "${box}" |
			sort -V |
			tail -n 1
	)}
	path=$(vagrant_box_path "${box}")
	TZ=UTC find "$vagrant_home/boxes/${path}/${version}" -type f -name metadata.json -print0 2>/dev/null |
		xargs -0 -n 1 stat -f %m |
		sort |
		head -n 1
}

workspace="$HOME/.cache/bento"

packer_box_build() {
	vm_name=${1}
	provision_powershell=${2}
	mkdir -p "$workspace"
	(
		cd "$workspace" || exit 1
		if [ -d .git ]; then
			git pull
			git reset --hard HEAD
		else
			git clone https://github.com/chef/bento.git .
		fi
		rm -rvf builds/build_complete
		var_file=os_pkrvars/windows/windows-11-aarch64.pkrvars.hcl
		if [ -n "$vm_name" ]; then
			echo "vm_name = \"$vm_name\"" >>$var_file
		fi
		if [ -n "$provision_powershell" ]; then
			echo "$provision_powershell" >>packer_templates/scripts/windows/provision.ps1
		fi
		packer init -upgrade packer_templates || true
		packer build \
			-only virtualbox-iso.vm \
			-var-file $var_file \
			-on-error cleanup \
			-force \
			packer_templates
	)
}

vagrant_box_add() {
	box=${1:?}
	box_file=$(find "$workspace/builds/build_complete" -type f -name "*.box" -print -quit 2>/dev/null)
	# remove master vm for linked clones
	path=$(vagrant_box_path "${box}")
	master_id_file="${vagrant_home}/boxes/${path}/0/arm64/virtualbox/master_id"
	if [ -f "$master_id_file" ]; then
		VBoxManage unregistervm "$(cat "$master_id_file")" --delete-all
	fi
	# import new box
	vagrant box add "${box_file}" --name "${box}" --force --clean
	# prepare master vm for linked clones
	workdir=$(mktemp -d)
	trap 'rm -rf "$workdir"' EXIT
	(
		cd "$workdir" || exit 1
		# vagrant init --minimal "$box"
		cat >Vagrantfile <<EOF
Vagrant.configure("2") do |config|
  config.vm.box = "$box"
  config.vm.provider "virtualbox" do |v|
    v.linked_clone = true
  end
end
EOF
		vagrant up
		vagrant destroy --force
	)
}

box_build_add() {
	box=${1:?}
	provision_powershell=${2}
	vm_name=${box##*/}
	packer_box_build "$vm_name" "$provision_powershell"
	vagrant_box_add "${box}"
}

visualstudio_box_update() {
	box="local/windows-visualstudio"
	box_epoch=$(vagrant_box_epoch "${box}")
	if [ -n "$box_epoch" ]; then
		pkg_epoch=$(date_epoch "$(winget_package_date "Microsoft.VisualStudio.Community")")
		if [ "$box_epoch" -gt "$pkg_epoch" ]; then
			exit
		fi
	fi
	box_build_add "$box" "
# https://docs.gitlab.com/runner/executors/custom/#prerequisite-software-for-running-a-job

Write-Host 'Installing Git...'
winget install --source winget Git.Git

Write-Host 'Installing GitLab Runner...'
winget install --source winget GitLab.Runner

Write-Host 'Installing Microsoft PowerShell...'
winget install --source winget Microsoft.PowerShell

Write-Host 'Configurating Git...'
New-ItemProperty -Path 'HKLM:/SYSTEM/CurrentControlSet/Control/FileSystem' -Name 'LongPathsEnabled' -Value 1 -PropertyType DWORD -Force
C:/Progra~1/Git/bin/git config --system core.longpaths true
C:/Progra~1/Git/bin/git lfs install
C:/Progra~1/Git/bin/git config --system --unset credential.helper
C:/Progra~1/Git/bin/git config --system credential.helper store

# https://learn.microsoft.com/en-us/visualstudio/install/use-command-line-parameters-to-install-visual-studio?view=visualstudio

Write-Host 'Installing Microsoft Visual Studio Community Edition with Native Desktop workload...'
winget install --source winget Microsoft.VisualStudio.Community --override '--quiet --wait --add Microsoft.VisualStudio.Workload.NativeDesktop --includeRecommended'
"
}

cmd_update() {
	visualstudio_box_update
}

tools="git packer vagrant VBoxManage"

check_tools() {
	for tool in $tools; do
		command -v "${tool}" >/dev/null 2>&1 || (
			echo "Missing ${tool}" >&2
			exit 1
		)
	done
}

CRON_TAG="# windows-box-builder"
CRON_HOUR=20
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SELF="${SCRIPT_DIR}/$(basename "$0")"

cmd_schedule() {
	check_tools

	# Collect unique directories of required tools so cron can find them
	tool_path=""
	for tool in $tools ioreg; do
		tool_bin="$(command -v "${tool}" 2>/dev/null)" || continue
		tool_dir="$(dirname "${tool_bin}")"
		case ":${tool_path}:" in
		*:"${tool_dir}":*) ;;
		"${tool_dir}":*) ;;
		*:"${tool_dir}") ;;
		*) tool_path="${tool_path:+${tool_path}:}${tool_dir}" ;;
		esac
	done

	cron_line="0 ${CRON_HOUR} * * * LANG=C.UTF-8 PATH=\"${tool_path}:\$PATH\" CRON_LOG=1 sh ${SELF} update ${CRON_TAG}"
	(
		crontab -l 2>/dev/null | grep -v "${CRON_TAG}" || true
		echo "${cron_line}"
	) | crontab -
	echo "Cron job installed (daily at ${CRON_HOUR}:00 local time)"
}

cmd_unschedule() {
	before="$(crontab -l 2>/dev/null)" || true
	after="$(echo "${before}" | grep -v "${CRON_TAG}")" || true
	if [ "${before}" != "${after}" ]; then
		echo "${after}" | crontab -
		echo "Cron job removed"
	fi
}

usage() {
	cat <<EOF
Usage: $(basename "$0") <command>

Automated Windows Vagrant/VirtualBox box builder using Chef/Bento.

Commands:
  update       Build a new image only if the latest one is outdated or missing
  schedule     Register a daily cron job that runs 'update'
  unschedule   Remove scheduled cron job
  help         Show this message
EOF
}

[ $# -ne 1 ] && {
	usage
	exit 1
}
case "$1" in
update) cmd_update ;;
schedule) cmd_schedule ;;
unschedule) cmd_unschedule ;;
help) usage ;;
*)
	echo "ERROR: Unknown command '$1'" >&2
	usage
	exit 1
	;;
esac
