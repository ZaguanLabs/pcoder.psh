# ZSH_VERSION identifies the underlying Zsh, not the psh release.
zcoder_psh_supported() {
  case $1 in
    1.0.0-rc<->) [[ $1 == 1.0.0-rc<10-> ]] ;;
    <1->.<->.<->(|-rc<->)) return 0 ;;
    *) return 1 ;;
  esac
}

zcoder_require_psh() {
  emulate -L zsh
  # Use the running shell even if PATH points at a different installation.
  # The packaged release path includes the version and build ID, so normal
  # startup needs no subprocess. Query the binary for custom installations.
  local exe=/proc/$$/exe version banner
  if [[ -x $exe ]]; then
    exe=${exe:A}
  else
    exe=${commands[$ZSH_NAME]:A}
  fi
  if [[ $exe == */releases/<->.<->.<->(|-rc<->)-[[:xdigit:]]*/bin/psh ]]; then
    version=${exe:h:h:t}
    version=${version%-*}
  elif [[ -x $exe ]] && banner=$("$exe" --version 2>/dev/null) && [[ $banner == 'psh '* ]]; then
    version=${${banner#psh }%% *}
  fi
  zcoder_psh_supported "$version" && return 0
  print -ru2 -- "Error: pcoder.psh requires psh 1.0.0-rc10 or newer (found ${version:-${banner:-unknown shell}})."
  return 1
}

# Locate the scripts shipped alongside psh's autoload functions.
zcoder_psh_script() {
  local directory
  for directory in "${fpath[@]}"; do
    if [[ -r "$directory/zjson" && -r "$directory:h/scripts/$1" ]]; then
      REPLY="$directory:h/scripts/$1"
      return 0
    fi
  done
  print -ru2 -- "Error: psh bundled script unavailable: $1"
  return 1
}
