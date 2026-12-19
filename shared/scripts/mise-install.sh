#!/usr/bin/env bash
#
# Installs exactly the tools a directory's own mise config pins (its
# mise.toml: an OpenTofu root module, a factory or workspace folder) --
# nothing from parent directories such as the repository root, or from global
# config -- and checks that every tool the job needs is among them. Missing
# ones are listed all at once, rather than failing one check at a time. See
# scope_mise_to_module in common.sh for how.
#
# With SEARCH_PARENTS or SHARED_MISE_CONFIG, other configs count too: the
# parent directories' or the one named. Then it installs what the directory's
# own config pins and, of the rest, only the tools the job needs. See
# scope_mise_to_job in common.sh.
#
# Environment variables:
#   WORKING_DIR    - the directory whose tools to install (required)
#   REQUIRED_TOOLS - mise tool names the job needs, space- or
#                    newline-separated (required)
#   INSTALL        - "false" to only check REQUIRED_TOOLS are pinned,
#                    installing nothing (default: true)
#   SEARCH_PARENTS - "true": read the mise configs of the directories above
#                    it too, up to the repository root (default: false)
#   SHARED_MISE_CONFIG - a mise config the directory shares with others,
#                    relative to the repository root; its parents' configs
#                    are then not read (default: none)
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=shared/scripts/common.sh
source "$SCRIPT_DIR/common.sh"

ensure_mise
require_env REQUIRED_TOOLS "Pass the tools the job needs as required-tools, e.g. opentofu."
log_config WORKING_DIR REQUIRED_TOOLS INSTALL
required=()
while IFS= read -r tool; do
  required+=("$tool")
done < <(list_items "$REQUIRED_TOOLS" | sort -u)

if is_true "${SEARCH_PARENTS:-}" || [ -n "${SHARED_MISE_CONFIG:-}" ]; then
  cd_working_dir_for_tools "${required[@]+"${required[@]}"}" # fails if there's no config
else
  cd_working_dir
  config_found=false
  for config in mise.toml .mise.toml mise/config.toml .mise/config.toml .config/mise.toml .config/mise/config.toml; do
    if [ -f "$config" ]; then
      config_found=true
      break
    fi
  done
  if [ "$config_found" = false ]; then
    log_error "No mise config in ${WORKING_DIR}. Every root module, factory or workspace folder pins its own tools: add a mise.toml there, e.g. 'mise use $(list_items "$REQUIRED_TOOLS" | sed 's/$/@<version>/' | tr '\n' ' ')'."
    exit 1
  fi
fi

if is_true "${INSTALL:-true}"; then
  log_cmd mise install
  if ! mise install; then
    runtime=""
    if [ -n "${JOB_MISE_CONFIGS:-}" ]; then
      runtime=" If its message says a command wasn't found, pin the tool that has it (e.g. node, python or go) in ${WORKING_DIR}/mise.toml: the job installs only its own tools from any other config."
    fi
    log_error "mise install failed in ${WORKING_DIR}. Check each tool and version in ${JOB_MISE_CONFIGS:-its mise config} exists ('mise ls-remote <tool>').${runtime}"
    exit 1
  fi
  log_info "Tools for ${WORKING_DIR}:"
  mise ls --current
fi

missing=()
for tool in "${required[@]+"${required[@]}"}"; do
  if [ -z "$(mise current "$tool" 2> /dev/null)" ]; then
    missing+=("$tool")
  fi
done

if [ ${#missing[@]} -gt 0 ]; then
  if [ -n "${JOB_MISE_CONFIGS:-}" ]; then
    log_error "Not pinned for ${WORKING_DIR}: ${missing[*]}. $(mise_pin_hint "${missing[0]}")"
    exit 1
  fi
  log_error "${WORKING_DIR}'s mise config doesn't pin: ${missing[*]}. The enabled checks need them; add them there (e.g. 'mise use ${missing[0]}@<version>'), or turn those checks off. Tools pinned in parent directories, like the repository root, aren't used."
  exit 1
fi

log_success "Every tool the job needs is pinned: $(list_items "$REQUIRED_TOOLS" | tr '\n' ' ')"
