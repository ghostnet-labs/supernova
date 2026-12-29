#!/usr/bin/env zsh
# Kubernetes: kcontext, knodes, knotready, klabels, ktaints, and kpods.
# .zshrc sources every file in dotfiles/functions/.

_kcontext_help() {
  _say help <<'EOF'
Usage:
  kcontext

Description:
  Pick a Kubernetes context and switch to it, and to the namespace that a work
  setup names in K8S_SWITCH_NAMESPACE.

Options:
  -h, --help  Show this help.

Examples:
  kcontext
EOF
}

# toolbox: kubernetes interactive | Pick a Kubernetes context and switch to it.
# toolbox-example: kcontext
kcontext() {
  (( $# == 0 )) || { _help_only kcontext "$@"; return }
  _say action "Select a Kubernetes context:"
  local context=$(kubectl config get-contexts -o name | fzf --prompt="Context > ")
  [[ -z "$context" ]] && _say info "No context selected." && return

  kubectl config use-context "$context" >/dev/null || return

  # A work overlay may set K8S_SWITCH_NAMESPACE to the namespace it uses.
  if [[ -n "${K8S_SWITCH_NAMESPACE:-}" ]]; then
    kubectl config set-context --current --namespace="$K8S_SWITCH_NAMESPACE" >/dev/null || return
    _say pass "Switched to context: $context with namespace: $K8S_SWITCH_NAMESPACE"
  else
    _say pass "Switched to context: $context"
  fi
}

_knotready_help() {
  _say help <<'EOF'
Usage:
  knotready [OPTIONS]

Description:
  List Kubernetes nodes whose Ready status is not exactly Ready.

Options:
  -w, --watch  Refresh every two seconds.
  -h, --help   Show this help.

Examples:
  knotready
  knotready --watch
  knotready | sort
EOF
}

_klabels_help() {
  _say help <<'EOF'
Usage:
  klabels [OPTIONS] NODE [KUBECTL-ARGS...]

Description:
  Print one Kubernetes node's labels as key=value pairs. Extra arguments are
  passed to kubectl get node before this helper requests JSON output.

Options:
  -w, --watch  Refresh every two seconds.
  -h, --help   Show this help.

Examples:
  klabels rack1-node1
  klabels --watch rack1-node1
  klabels rack1-node1 --context prod
EOF
}

_ktaints_help() {
  _say help <<'EOF'
Usage:
  ktaints [OPTIONS] NODE [KUBECTL-ARGS...]

Description:
  Print one Kubernetes node's taints as key=value:effect entries. Extra
  arguments are passed to kubectl get node before this helper requests JSON.

Options:
  -w, --watch  Refresh every two seconds.
  -h, --help   Show this help.

Examples:
  ktaints rack1-node1
  ktaints --watch rack1-node1
  ktaints rack1-node1 --context prod
EOF
}

_knodes_help() {
  _say help <<'EOF'
Usage:
  knodes [OPTIONS] RACK [RACK ...]

Description:
  List Kubernetes nodes belonging to one or more racks.

Options:
  -w, --watch  Refresh every two seconds.
  -h, --help   Show this help.

Examples:
  knodes rack1
  knodes rack1 rack2
  knodes --watch rack1
EOF
}

_kpods_help() {
  _say help <<'EOF'
Usage:
  kpods [OPTIONS] NODE

Description:
  List Pods across all namespaces scheduled on one Kubernetes node.

Options:
  -w, --watch  Refresh every two seconds.
  -h, --help   Show this help.

Examples:
  kpods rack1-node1
  kpods --watch rack1-node1
  kpods rack1-node1 | rg -v Running
EOF
}

# toolbox: kubernetes | List Kubernetes nodes that are not Ready.
# toolbox-args: [--watch]
# toolbox-example: knotready
# toolbox-example: knotready --watch
knotready() {
  if (( $# > 1 )); then
    _say usage knotready "does not take positional arguments"
    return 2
  fi

  case "$1" in
    -h|--help)
      _knotready_help
      return 0
      ;;
    --watch)
      set -- -w
      ;;
    -w|"")
      ;;
    *)
      _say usage knotready "unknown argument: $1"
      return 2
      ;;
  esac

  if [[ "$1" == "-w" ]]; then
    watch -n2 'kubectl get nodes --no-headers | awk '"'"'$2 != "Ready" {print $1, $2}'"'"
  else
    kubectl get nodes --no-headers | awk '$2 != "Ready" {print $1, $2}'
  fi
}

# toolbox: kubernetes | Show one Kubernetes node's labels.
# toolbox-args: [--watch] NODE [KUBECTL-ARGS...]
# toolbox-example: klabels rack1-node1
# toolbox-example: klabels --watch rack1-node1
# toolbox-example: klabels rack1-node1 --context prod
klabels() {
  local do_watch=false
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    _klabels_help
    return 0
  fi
  if [[ "$1" == "-w" || "$1" == "--watch" ]]; then
    do_watch=true
    shift
  fi
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    _klabels_help
    return 0
  fi

  if [[ -z "$1" ]]; then
    _say usage klabels "a node name is required"
    return 2
  fi
  local node="$1"
  shift

  if $do_watch; then
    if command -v jq >/dev/null 2>&1; then
      watch -n2 "kubectl get node $node $* -o json | jq -r '.metadata.labels | to_entries[] | \"\(.key)=\(.value)\"'"
    else
      watch -n2 "kubectl get node $node $* -o jsonpath='{range \$k,\$v := .metadata.labels}{printf \"%s=%s\n\", \$k, \$v}{end}'"
    fi
  else
    if command -v jq >/dev/null 2>&1; then
      kubectl get node "$node" "$@" -o json |
        jq -r '.metadata.labels | to_entries[] | "\(.key)=\(.value)"'
    else
      # Fallback if jq isn't installed
      kubectl get node "$node" "$@" \
        -o jsonpath='{range $k,$v := .metadata.labels}{printf "%s=%s\n", $k, $v}{end}'
    fi
  fi
}

# toolbox: kubernetes | Show one Kubernetes node's taints.
# toolbox-args: [--watch] NODE [KUBECTL-ARGS...]
# toolbox-example: ktaints rack1-node1
# toolbox-example: ktaints --watch rack1-node1
# toolbox-example: ktaints rack1-node1 --context prod
ktaints() {
  local do_watch=false
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    _ktaints_help
    return 0
  fi
  if [[ "$1" == "-w" || "$1" == "--watch" ]]; then
    do_watch=true
    shift
  fi
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    _ktaints_help
    return 0
  fi

  if [[ -z "$1" ]]; then
    _say usage ktaints "a node name is required"
    return 2
  fi
  local node="$1"
  shift

  if $do_watch; then
    watch -n2 "kubectl get node $node $* -o jsonpath='{range .spec.taints[*]}{.key}={.value}:{.effect}{\"\\n\"}{end}'"
  else
    kubectl get node "$node" "$@" -o jsonpath='{range .spec.taints[*]}{.key}={.value}:{.effect}{"\n"}{end}'
  fi
}

# toolbox: kubernetes | List Kubernetes nodes belonging to racks.
# toolbox-args: [--watch] RACK [RACK ...]
# toolbox-example: knodes rack1
# toolbox-example: knodes rack1 rack2
# toolbox-example: knodes --watch rack1
knodes() {
  local do_watch=false
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    _knodes_help
    return 0
  fi
  if [[ "$1" == "-w" || "$1" == "--watch" ]]; then
    do_watch=true
    shift
  fi
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    _knodes_help
    return 0
  fi
  if [[ $# -eq 0 ]]; then
    _say usage knodes "specify at least one rack name"
    return 2
  fi

  local condition='NR == 1'
  for rack in "$@"; do
    condition+=" || \$1 ~ /${rack}-/"
  done

  if $do_watch; then
    watch -n2 "kubectl get nodes | awk '${condition}'"
  else
    kubectl get nodes | awk "$condition"
  fi
}

# toolbox: kubernetes | List Pods scheduled on a node.
# toolbox-args: [--watch] NODE
# toolbox-example: kpods rack1-node1
# toolbox-example: kpods --watch rack1-node1
kpods() {
  local do_watch=false
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    _kpods_help
    return 0
  fi
  if [[ "$1" == "-w" || "$1" == "--watch" ]]; then
    do_watch=true
    shift
  fi
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    _kpods_help
    return 0
  fi

  if [[ -z "$1" ]]; then
    _say usage kpods "a node name is required"
    return 2
  fi

  if $do_watch; then
    watch -n2 "kubectl get pods -A --field-selector spec.nodeName=$1"
  else
    kubectl get pods -A --field-selector spec.nodeName="$1"
  fi
}
