#!/usr/bin/env bash
#
# Installs exactly the tools a directory's own mise config pins (its
# mise.toml: an OpenTofu root module, a factory or workspace folder), over
# the config SHARED_MISE_CONFIG names, if any -- nothing from other parent
# directories such as the repository root, or from global config -- and
# checks that every tool the job needs is among them. Missing ones are
# listed all at once, rather than failing one check at a time. See
# scope_mise_to_module in common.sh for how.
#
# Environment variables:
#   WORKING_DIR    - the directory whose tools to install (required)
#   REQUIRED_TOOLS - mise tool names the job needs, space- or
#                    newline-separated (required)
#   INSTALL        - "false" to only check REQUIRED_TOOLS are pinned,
#                    installing nothing (default: true)
#   SHARED_MISE_CONFIG - a mise config the directory shares with others,
#                    relative to the repository root (default: none). The
#                    directory then needs no config of its own.
#

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=shared/scripts/common.sh
source "$SCRIPT_DIR/common.sh"

ensure_mise
require_env REQUIRED_TOOLS "Pass the tools the job needs as required-tools, e.g. opentofu."
log_config WORKING_DIR REQUIRED_TOOLS INSTALL
cd_working_dir

config_found=false
if [ -n "${SHARED_MISE_CONFIG:-}" ]; then
  config_found=true # cd_working_dir checked it exists
fi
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

if is_true "${INSTALL:-true}"; then
  log_cmd mise install
  if ! mise install; then
    log_error "mise install failed in ${WORKING_DIR}. Check each tool and version in its mise config${SHARED_MISE_CONFIG:+ and ${SHARED_MISE_CONFIG}} exists ('mise ls-remote <tool>')."
    exit 1
  fi
  log_info "Tools for ${WORKING_DIR}:"
  mise ls --current
fi

missing=()
while IFS= read -r tool; do
  if [ -z "$(mise current "$tool" 2> /dev/null)" ]; then
    missing+=("$tool")
  fi
done < <(list_items "$REQUIRED_TOOLS" | sort -u)

if [ ${#missing[@]} -gt 0 ]; then
  if [ -n "${SHARED_MISE_CONFIG:-}" ]; then
    log_error "${WORKING_DIR}'s tools don't pin: ${missing[*]} (read ${WORKING_DIR}/mise.toml, then ${SHARED_MISE_CONFIG}). Add it to either, e.g. 'mise use --path ${SHARED_MISE_CONFIG} ${missing[0]}@<version>'. Nothing else is read."
    exit 1
  fi
  log_error "${WORKING_DIR}'s mise config doesn't pin: ${missing[*]}. The enabled checks need them; add them there (e.g. 'mise use ${missing[0]}@<version>'), or turn those checks off. Tools pinned in parent directories, like the repository root, aren't used."
  exit 1
fi

log_success "Every tool the job needs is pinned: $(list_items "$REQUIRED_TOOLS" | tr '\n' ' ')"
