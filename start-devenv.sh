#!/bin/bash

set -o nounset
set -o errexit
set -o pipefail

CURDIR="$(realpath "$(dirname "$0")")"
REPO_DOTFILES="$CURDIR/lima-vm/dotfiles"
COPY_SRC=""
NAME="${LIMA_VM_NAME:-lima-kilo}"

help() {
    cat <<EOH
Usage: $0 [options] -- [extra_args]

This script will create, start, and configure a VM running lima-kilo.

Options:
  --name [NAME]       Specify a name for the VM. Defaults to "lima-kilo", use LIMA_VM_NAME to set via env.
  --ha                Create a multi-node Kubernetes cluster. This is more
                      similar to the production setup, but uses more resources
                      and is less stable (see T385082).
  --recreate          If the VM already exists, it will be removed and created anew.
  --dotfiles [PATH]   Specify a path for copying dotfiles to the VM's home directory.
                      If the --dotfiles flag is not provided, it defaults to using the
                      LIMA_KILO_DOTFILES environment variable, if set.
  --no-cache          Specify this to avoid using container image caches during setup.
                      By default a cache disk is created and all container images
                      directories are mounted to this disk to speed up setup.
  --enable-dualstack  Enable dual stack ip family support in kind.
  --ipv6-subnet       Specify an IPv6 supernet which node subnets are allocated out of.
  --ipv6-tunnel       Setup an IPv6 tunnel inside the VM, providing connectivity for pods.
  --tags TAGS         Only run plays and tasks tagged with these values.
                      This argument accepts comma seperated or ranged arguments.
                      .e.g.:
                      --tags tag1: (from tag1 to end, tag1 inclusive)
                      --tags :tag4 (from start to tag4, tag4 inclusive)
                      --tags tag1:tag4 (from tag1 to tag4, both inclusive)
                      --tags tag1,tag2,tag3
  --toolforge-deploy-branch [BRANCH]
      Use a specific branch of the "toolforge-deploy" repo to deploy Toolforge
      components. If not specified, it will use the "main" branch.

Extra args:
    These will be passed through to ansible, some useful ones are:
    -e EXTRA_VARS, --extra-vars EXTRA_VARS
        set additional variables as key=value or YAML/JSON, if filename prepend with @. This argument may be specified
        multiple times.
    -v, --verbose
        Causes Ansible to print more debug messages. Adding multiple -v will increase the verbosity, the builtin
        plugins currently evaluate up to -vvvvvv. A reasonable level to start is -vvv, connection debugging might
        require -vvvv. This argument may be specified multiple times.
    For others check ansible-playbook --help


Environment variables:
    LIMA_VM_NAME
        If passed, will use this as name for the lima-kilo instanace, see --name also.

    LIMA_KILO_DOTFILES
        If set to a username, will copy the dotfiles from $REPO_DOTFILES/\$LIMA_KILO_DOTFILES to the VM user home
        directory. See --dotfiles also.
        Example:
            LIMA_KILO_DOTFILES=dcaro

    LIMA_KILO_SSH_PORT
        If set, pins the host port Lima forwards to the VM's SSH server (ssh.localPort), so it stays the same
        across VM recreations. Only applies when the VM is created. Defaults to 0 (Lima picks a free port).
        Example:
            LIMA_KILO_SSH_PORT=64797

    TOOLFORGE_REPOS_DIR
        If set to a path, it will add this as a mount under the user \$HOME/toolforge directory, useful if you want to
        have access to your locally modified code within lima-kilo
EOH
}

parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --name)
                if [[ -n "${2:-}" && ! ${2:-} == "--"* ]]; then
                    NAME="$2"
                    shift 2
                else
                    echo "Error: --name option requires an argument."
                    exit 1
                fi
                ;;
            --ha)
                high_availability="true"
                shift
                ;;
            --recreate)
                recreate="true"
                shift
                ;;
            --no-cache)
                use_cache="false"
                shift
                ;;
            --enable-dualstack)
                enable_dualstack="true"
                shift
                ;;
            --ipv6-subnet)
                ipv6_subnet="$2"
                shift 2
                ;;
            --ipv6-tunnel)
                enable_ipv6_tunnel="true"
                shift
                ;;
            --tags)
                if [[ -n "${2:-}" && ! ${2:-} == "--"* ]]; then
                    tags="$2"
                    shift 2
                else
                    echo "Error: --tags option requires an argument."
                    exit 1
                fi
                ;;
            --toolforge-deploy-branch)
                if [[ -n "${2:-}" && ! ${2:-} == "--"* ]]; then
                    TOOLFORGE_DEPLOY_BRANCH="$2"
                    shift 2
                else
                    echo "Error: --toolforge-deploy-branch option requires an argument."
                    exit 1
                fi
                ;;
            --dotfiles)
                if [[ -n "${2:-}" && ! ${2:-} == "--"* ]]; then
                    if [[ -d "$2" ]]; then
                        COPY_SRC="$(realpath "$2")"
                    elif [[ -d "$REPO_DOTFILES/$2" ]]; then
                        COPY_SRC="$REPO_DOTFILES/$2"
                    else
                        echo "Error: Directory not found: $2"
                        exit 1
                    fi
                    shift 2
                else
                    echo "Error: --dotfiles option requires a path."
                    exit 1
                fi
                ;;
            --help)
                help
                exit 0
                ;;
            --)
                shift
                ansible_args=("$@")
                shift $#
                ;;
            *)
                echo "Unknown option: $1"
                help
                exit 1
                ;;
        esac
    done

    if [[ "$COPY_SRC" == "" ]] && [[ "${LIMA_KILO_DOTFILES:-}" != "" ]]; then
        if [[ -d "$(realpath "$LIMA_KILO_DOTFILES")" ]]; then
            COPY_SRC="$(realpath "$LIMA_KILO_DOTFILES")"
        elif [[ -d "$REPO_DOTFILES/$LIMA_KILO_DOTFILES" ]]; then
            COPY_SRC="$REPO_DOTFILES/$LIMA_KILO_DOTFILES"
        else
            echo "Error: Unable to find dotfiles, directory not found: $LIMA_KILO_DOTFILES"
            echo "Provide a full path, or set LIMA_KILO_DOTFILES to one of the following:"
            ls "$REPO_DOTFILES"
            exit 1
        fi
    fi
}

prompt() {
    local message="${1?}"
    local response

    while true; do
        echo -e "$message [Y/n]"
        read -r response

        case "$response" in
            y|"")
                return 0
                ;;
            n)
                return 1
                ;;
            *)
                echo "Invalid response \"$response\", try again."
                ;;
        esac
    done
}


check_limactl_version() {
    local cur_version
    cur_version=$(limactl --version)

    if ! [[ "$cur_version" =~ \ ([[:digit:]]+)\.([[:digit:]]+)\. ]] \
        || (( BASH_REMATCH[1] < 2 || (BASH_REMATCH[1] == 2 && BASH_REMATCH[2] < 3) )); then
        echo "WARNING: your version of limactl is a bit old, you should consider upgrading to the latest >=2.3"
    fi
}

main() {
    local high_availability="false"
    local recreate="false"
    local use_cache="true"
    local enable_dualstack="false"
    local ipv6_subnet=""
    local enable_ipv6_tunnel="false"
    local response
    local extra_create_opts
    local tags=""
    declare -a ansible_args

    check_limactl_version

    if [[ "${TOOLFORGE_REPOS_DIR:-}" != "" ]]; then
        toolforge_repos_replace="s|@@TOOLFORGE_REPOS_DIR_PLACEHOLDER@@|$TOOLFORGE_REPOS_DIR|g"
    else
        toolforge_repos_replace="s|.*@@TOOLFORGE_REPOS_DIR_PLACEHOLDER@@.*||g"
    fi
    sed \
        -e "s|@@LIMA_KILO_DIR_PLACEHOLDER@@|$CURDIR|g" \
        -e "s|@@SSH_LOCAL_PORT_PLACEHOLDER@@|${LIMA_KILO_SSH_PORT:-0}|g" \
        -e "$toolforge_repos_replace" \
        "$CURDIR/lima-vm/lima-kilo.yaml.tpl" \
    > "$CURDIR/lima-vm/lima-kilo.yaml"

    parse_args "$@"

    local toolforge_deploy_branch="${TOOLFORGE_DEPLOY_BRANCH:-main}"

    if [[ "$tags" != "" ]]; then
        ansible_args+=("--tags" "$tags")
    fi
    ansible_args+=("--extra-vars" "use_cache=${use_cache}")
    ansible_args+=("--extra-vars" "enable_dualstack=${enable_dualstack}")
    ansible_args+=("--extra-vars" "kind_high_availability=${high_availability}")
    ansible_args+=("--extra-vars" "lima_kilo_toolforge_deploy_branch=${toolforge_deploy_branch}")
    ansible_args+=("--extra-vars" "enable_ipv6_tunnel=${enable_ipv6_tunnel}")

    if [[ -n "$ipv6_subnet" ]];
    then
      ansible_args+=("--extra-vars" "lima_kilo_ipv6_cluster_subnet=${ipv6_subnet}")
    fi

    if [[ "$enable_ipv6_tunnel" == "true" ]];
    then
      if [[ ! -f "$CURDIR/ipv6-tunnel.local.yaml" ]];
      then
        echo "If --ipv6-tunnel is specified, you must add the tunnel configuration to ipv6-tunnel.local.yaml"
        exit 1;
      fi
      ansible_args+=("--extra-vars" "@ipv6-tunnel.local.yaml")
    fi

    command -v limactl >/dev/null || {
        echo "Limactl does not seem to be installed, you can install it from https://lima-vm.io/"
        exit 1
    }

    if [[ "$recreate" == "true" ]] && [[ "$tags" != "" ]]; then
        echo "You can either specify \"recreate\" or \"tags\" at the same time, not both"
        exit 1
    fi

    if [[ $(uname -m) == 'arm64' ]]; then
        extra_create_opts=(
            --vm-type=vz
            --rosetta
        )
    else
        # The cloud Debian VM does not support the default 9p
        # See T384142
        extra_create_opts=(
            --mount-type=reverse-sshfs
        )
    fi

    if [[ "$use_cache" == "true" ]]; then
        # not `grep -q` to avoid https://www.shellcheck.net/wiki/SC2337
        if ! limactl disk list cache | grep cache >/dev/null; then
            limactl disk create cache --size 50GiB
        fi
        sed -i.bak -e "s|#@@ADDITIONAL_DISKS_PLACEHOLDER@@||g" "$CURDIR/lima-vm/lima-kilo.yaml" \
        && rm "$CURDIR/lima-vm/lima-kilo.yaml.bak"
    fi
    # you want to always attempt unlocking disk
    limactl disk unlock cache

    if [[ "$recreate" == "false" ]] && limactl list | grep "$NAME"; then
        message="\n${NAME} VM already exists, do you want to recreate it (\"n\" re-runs ansible on the VM)?"
        if prompt "$message"; then
            recreate="true"
        fi
    fi

    if [[ "$recreate" == "true" ]] && limactl list | grep "$NAME"; then
        limactl stop -f "$NAME" || :
        limactl delete "$NAME"
    fi

    if ! limactl list | grep "$NAME"; then
        limactl create --tty=false --name "$NAME" "${extra_create_opts[@]}" "$CURDIR/lima-vm/lima-kilo.yaml"
    fi

    limactl start "$NAME"
    # the hostname contains the `lima-` prefix by default, see https://github.com/lima-vm/lima/discussions/1634
    # override it to remove the duplicated `lima` keyword
    limactl shell "$NAME" -- sudo hostnamectl hostname "$NAME"
    limactl shell "$NAME" -- /mnt/lima-kilo/lima-vm/install.sh "${ansible_args[@]+"${ansible_args[@]}"}"

    if [[ "$COPY_SRC" != "" ]]; then
        limactl copy --recursive "$COPY_SRC" "${NAME}:~"
    fi

    echo "########################################################"
    echo "Now you can start a shell in your new $NAME VM with:"
    echo "    limactl shell $NAME"
}


main "$@"
