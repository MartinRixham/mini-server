# shellcheck shell=bash
# /home is a symlink to /var/home, and shells started in a toolbox container
# get the resolved path, /var/home/<user>. That doesn't match $HOME, so bash
# shows it in full instead of as ~. Switch to the same directory under $HOME.
# Read on the host, and in toolbox containers through toolbox-terminal's
# prompt.sh (see the Containerfile).

[ -n "${BASH_VERSION:-}" ] || return 0
case $- in *i*) ;; *) return 0 ;; esac

__home_path() {
    local real
    real=$(readlink -f -- "$HOME") || return 0
    [ "$real" != "$HOME" ] && [ "$real" != / ] || return 0
    case $PWD/ in
        "$real"/*) cd -- "$HOME${PWD#"$real"}" 2> /dev/null || return 0 ;;
    esac
}
__home_path
unset -f __home_path
