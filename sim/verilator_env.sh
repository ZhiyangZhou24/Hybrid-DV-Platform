# Sourced by the two QEMU/Verilator launchers. Prefer an installed toolchain.
select_verilator() {
  local cache=$1 repo=$2 src bin obj
  if [[ -z ${VERILATOR:-} ]]; then
    VERILATOR=$(command -v verilator || true)
  fi
  if [[ -z $VERILATOR ]]; then
    for bin in "$repo"/{deps,.deps}/verilator-5.038/bin/verilator \
               "$repo"/{../deps,../../deps}/verilator-5.038/bin/verilator; do
      if [[ -x $bin ]]; then VERILATOR=$bin; break; fi
    done
  fi
  # A local Bazel build can have the compiler and generated headers separate
  # from the source includes. Assemble a private view without changing Bazel.
  if [[ -z $VERILATOR ]]; then
    for obj in "$repo"/.deps/bazel/*; do
      src=$obj/external/+coralnpu_deps_ext+verilator
      bin=$obj/execroot/_main/bazel-out/k8-opt-exec/bin/external/+coralnpu_deps_ext+verilator
      [[ -x $bin/verilator_bin && -f $bin/include/verilated.mk &&
         -f $bin/include/verilated_config.h && -f $src/include/verilated.cpp ]] || continue
      export VERILATOR_ROOT="$cache/toolchain"
      mkdir -p "$VERILATOR_ROOT/include"
      ln -sfn "$src/bin" "$VERILATOR_ROOT/bin"
      ln -sfn "$src"/include/* "$bin"/include/{verilated.mk,verilated_config.h} "$VERILATOR_ROOT/include/"
      export VERILATOR_AR=ar VERILATOR_CXX="${CXX:-g++}" VERILATOR_PYTHON3=python3
      VERILATOR=$bin/verilator_bin
      break
    done
  fi
  if [[ ! -x $VERILATOR ]]; then
    echo "Set VERILATOR to the Verilator executable" >&2
    return 1
  fi
}
