# Shared body for the bandwidth/latency jobs; sourced by bench_net_<1|2>node.pbs.  Expects: MODE (intra|inter).
#   intra: 2 ranks on ONE node, cores 0 and 1 (same socket)   -> shared-memory path
#   inter: 1 rank on each of TWO nodes, core 0                -> InfiniBand path
# Each toolchain is built and run through run_common.sh (same pbsdsh launcher as the application jobs).
# The 2-node job also runs a deliberate TCP control with Open MPI, to show what "slow" looks like.
set -uo pipefail
cd "${PBS_O_WORKDIR:?}"; TOP=$PBS_O_WORKDIR
SIFS=/home/pletzeralex/reannz40001/pletzeralex/ASP/sifs
JID=${PBS_JOBID%%.*}
mkdir -p logs runs mpitest
# keep a local copy of everything printed (PBS "-k oe" would leave it in the home directory)
exec > >(tee "$TOP/logs/bench-$MODE-$JID.log") 2>&1

case $MODE in
inter) NODES=2; PPN=1; PIN="0";   MAP="--map-by ppr:1:node --bind-to core --report-bindings" ;;
intra) NODES=1; PPN=2; PIN="0,1"; MAP="--map-by core --bind-to core --report-bindings" ;;
esac

# build the benchmark inside each image
apptainer exec --cleanenv -B "$TOP" $SIFS/gcc/bisicles-deps.sif    mpicc  -O2 "$TOP/mpitest/mpibench.c" -o "$TOP/mpitest/mpibench_gcc"
apptainer exec --cleanenv -B "$TOP" $SIFS/oneapi/bisicles-deps.sif mpiicx -O2 "$TOP/mpitest/mpibench.c" -o "$TOP/mpitest/mpibench_oneapi"

run() {  # run <tool> <label> : the rest of the environment is set by the caller
  local t=$1 label=$2
  ( export TOOL=$t NODES PPN REPEAT=1 RUN_TIMEOUT=${RUN_TIMEOUT:-300} VSUF=_bench_$label \
           EXE=$TOP/mpitest/mpibench_$t ARGS="" PIN_LIST=$PIN MAP_ARGS="$MAP"
    source "$TOP/pbs/run_common.sh" ) >/dev/null 2>&1
  W=$TOP/runs/${t}_${NODES}node-${JID}_bench_$label
  echo; echo "################ $label  ($MODE-node)"
  cat "$W/rep1.out"
  echo "---- transport evidence"
  case $t in
  gcc)    # UCX prints its chosen transports on stdout ("tag(sysv/memory rc_mlx5/... cma/memory ...)")
          grep -hE "ucp_worker.*(intra|inter)-node cfg" "$W/rep1.out" "$W/rep1.err" | sed 's/.*UCX  INFO *//' | sort -u ;;
  oneapi) grep -hiE "libfabric provider|provider|I_MPI_FABRICS|shm|ofi" "$W/rep1.out" "$W/rep1.err" | grep -v "^ *[0-9]* *[0-9.]* *[0-9.]*$" | head -6 ;;
  esac
  grep -iE "error|abort|fail|timed out" "$W/rep1.err" | head -3
}

( export OMPI_MCA_ARGS="--mca pml ucx --mca btl ^openib,tcp -x UCX_LOG_LEVEL=info"; run gcc gcc_ucx )
run oneapi oneapi_verbs
if [ "$MODE" = inter ]; then
  # control: Open MPI forced onto TCP sockets, no UCX, to show the cost of NOT using InfiniBand
  ( export OMPI_MCA_ARGS="--mca pml ob1 --mca btl self,sm,tcp"; run gcc gcc_tcp_control )
fi
echo; echo "== done"
