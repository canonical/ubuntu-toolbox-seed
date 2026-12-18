# Report the active Ubuntu toolbox container to container-aware VTE
# terminals (Ptyxis legacy OSC 777 termprops). libvte-2.91-common's
# vte-2.91.sh emits the OSC 7 working-directory and shell-integration
# sequences; this script only adds the container identity.
#
# /etc/profile sources all /etc/profile.d/*.sh for login shells, and
# Ubuntu's /etc/bash.bashrc sources /etc/profile.d/vte*.sh for
# interactive non-login bash shells. The vte- prefix fits both paths.

[ -t 1 ] || return 0

case "${BASH_VERSION:-}${ZSH_VERSION:-}" in
    "") return 0 ;;
esac

if [ -n "${__UBUNTU_TOOLBOX_CONTAINER_PUSHED:-}" ]; then
    return 0
fi
__UBUNTU_TOOLBOX_CONTAINER_PUSHED=1

__ubuntu_toolbox_container_name="${CONTAINER_ID:-${HOSTNAME:-ubuntu}}"
printf '\033]777;container;push;%s;distrobox\033\\' \
    "$__ubuntu_toolbox_container_name"

__ubuntu_toolbox_container_pop() {
    printf '\033]777;container;pop;;\033\\'
}
trap '__ubuntu_toolbox_container_pop' EXIT
