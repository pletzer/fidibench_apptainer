# Shared body for the fidibench upwindMpiCxx PBS jobs; sourced by run_<tool>_<N>node.pbs.
# Expects: TOOL (gcc|oneapi), NODES. Optional env: PPN, NUMCELLS, NSTEPS, REPEAT.
# Optional overrides for special tests (e.g. bench_net): PIN_LIST (Intel MPI core list), MAP_ARGS (Open MPI map/bind options).
#
# Machine (Cascade xd225v): 2 x AMD EPYC 9654, 96 cores/socket, SMT on => 384 hw threads,
#   NUMA node = socket, one NDR-200 IB port (mlx5_0). SMT siblings are cpu i and i+192.
# Placement: one rank per PHYSICAL core, PPN ranks/node (128: the code needs power-of-two sizes), PPN/2 per socket,
#   pinned to its core. Whole nodes (place=scatter:excl) so nothing else shares memory BW.
set -uo pipefail
cd "${PBS_O_WORKDIR:?}"
TOP=$PBS_O_WORKDIR
SIF=/home/pletzeralex/reannz40001/pletzeralex/ASP/sifs/$TOOL/bisicles-deps.sif
EXE=${EXE:-$TOP/build-$TOOL/upwind/cxx/upwindMpiCxx}
PPN=${PPN:-128}; NP=$((NODES*PPN)); NUMCELLS=${NUMCELLS:-1024}; NSTEPS=${NSTEPS:-10}; REPEAT=${REPEAT:-5}
JID=${PBS_JOBID%%.*}; TAG=${TOOL}_${NODES}node
W=$TOP/runs/$TAG-$JID${VSUF:-}; mkdir -p "$W" "$TOP/logs"
exec > >(tee "$TOP/logs/run-$TAG-$JID.log") 2>&1

echo "== $TAG: $NP ranks = $NODES node(s) x $PPN ranks, numCells=$NUMCELLS numSteps=$NSTEPS"
# unique hosts in the order PBS knows them: this order is the index pbsdsh -n expects
awk '!s[$1]++{print $1}' "$PBS_NODEFILE" | sed 's/\..*//' > "$W/hosts"
paste -d' ' "$W/hosts" <(yes "slots=$PPN" | head -$NODES) | sed 's/ slots=/ slots=/' > "$W/hostfile.ompi"
cat "$W/hosts" > "$W/hostfile.impi"
cat "$W/hosts" | tr '\n' ' '; echo

# --- remote-shell replacement -------------------------------------------------------------
# ssh between compute nodes is disabled on Cascade. mpiexec runs INSIDE the container,
# so they launch their per-node daemons with this wrapper instead of ssh: it uses the PBS
# task-manager (pbsdsh, bind-mounted from /opt/pbs) to start `apptainer exec <daemon>` on
# the target node.
APPT=$(command -v apptainer)
cat > "$W/pbsdsh_exec.sh" <<WRAP
#!/bin/bash
# usage: pbsdsh_exec.sh [ssh-style options] HOST command...   (HOST is looked up in the PBS host list)
echo "\$(date +%T) \$*" >> "$W/wrapper.log"
while [ \$# -gt 0 ]; do
  # pbsdsh -n indexes the lines of PBS_NODEFILE (one per mpiproc), not the hosts:
  # use the first line belonging to HOST
  idx=\$(grep -n -m1 "^\${1%%.*}\\(\\.\\|\\$\\)" "$PBS_NODEFILE" | cut -d: -f1)
  [ -n "\$idx" ] && break
  shift
done
shift
# Intel Hydra detects it runs in a container and prefixes the daemon command with
# "singularity exec <sif>"; drop that, we add our own apptainer wrapper below.
[ "\$1" = singularity ] && shift 3
exec /opt/pbs/bin/pbsdsh -v -n \$((idx-1)) -- $APPT exec --cleanenv -B $TOP --pwd $W $SIF bash -c "\$*" >> "$W/pbsdsh.log" 2>&1
WRAP
chmod +x "$W/pbsdsh_exec.sh"

# PBS task-manager variables pbsdsh needs inside the container (--cleanenv drops the rest)
PBSENV=()
for v in PBS_JOBID PBS_JOBCOOKIE PBS_NODENUM PBS_TASKNUM PBS_MOMPORT PBS_ENVIRONMENT PBS_NODEFILE; do
  PBSENV+=(--env "$v=${!v}")
done
CT="$APPT exec --cleanenv -B $TOP -B /opt/pbs -B /var/spool/pbs/aux --pwd $W ${PBSENV[*]} $SIF"

ARGS=${ARGS-"-numCells $NUMCELLS -numSteps $NSTEPS"}
case $TOOL in
oneapi)
  # Intel MPI (Hydra). Domain=core: one rank per physical core, compact order fills
  # socket 0 then socket 1 => PPN/2 ranks per socket. shm inside a node, OFI between nodes.
  # Explicit core list: PPN/2 physical cores on each socket (socket 0 = cpus 0-95, socket 1 = 96-191;
  # SMT siblings are cpu+192 and stay idle). Plain "compact" would put 96 ranks on socket 0 first.
  H=$((PPN/2)); PL=${PIN_LIST:-"0-$((H-1)),96-$((96+H-1))"}   # PIN_LIST overrides the default core list
  LAUNCH="export FI_PROVIDER=verbs I_MPI_PIN=1 I_MPI_PIN_PROCESSOR_LIST=$PL I_MPI_DEBUG=5 I_MPI_FABRICS=shm:ofi
  mpiexec -hostfile $W/hostfile.impi -n $NP -ppn $PPN -bootstrap ssh -bootstrap-exec $W/pbsdsh_exec.sh $EXE $ARGS" ;;
gcc)
  # Open MPI 5 (PRRTE). ppr:PPN/2:package puts PPN/2 ranks on every socket of every node,
  # bind-to core pins each rank to one physical core (both SMT siblings left to that rank).
  LAUNCH="mpiexec --hostfile $W/hostfile.ompi -n $NP ${MAP_ARGS-"--map-by ppr:$((PPN/2)):package --bind-to core --report-bindings"} \
    --prtemca plm_ssh_agent $W/pbsdsh_exec.sh --prtemca plm_ssh_no_tree_spawn 1 \
    ${OMPI_MCA_ARGS---mca pml ucx --mca btl ^openib,tcp} $EXE $ARGS" ;;
esac

for r in $(seq 1 "$REPEAT"); do
  echo "---- repeat $r"
  timeout ${RUN_TIMEOUT:-3600} $CT bash -c "ulimit -s unlimited; $LAUNCH" > "$W/rep$r.out" 2> "$W/rep$r.err"
  echo "exit=$?"; grep -E "times min|Check sum|Domain decomp" "$W/rep$r.out"
done
echo "---- binding / fabric report (repeat 1)"
head -3 "$W/rep1.err"; grep -iE "provider|libfabric|ucx|bind|pinning|Rank +Pid" "$W/rep1.err" | head -12
echo "== done"
