# Shared body for the 2-node MPI smoke test; sourced by mpitest_<gcc|oneapi>.pbs.  Expects: TOOL (gcc|oneapi).
# Submit from the cascade/ directory (PBS_O_WORKDIR), e.g.  qsub mpitest/pbs/mpitest_gcc.pbs
# It (1) compiles mpitest.c inside the image, (2) runs it on 2 nodes x 4 ranks through pbs/run_common.sh
# (same pbsdsh launcher as the application), and (3) prints PASS only if the ranks ran on TWO different
# hosts and the allreduce gave the expected value.
set -uo pipefail
cd "${PBS_O_WORKDIR:?}"; TOP=$PBS_O_WORKDIR
SIFS=/home/pletzeralex/reannz40001/pletzeralex/ASP/sifs
JID=${PBS_JOBID%%.*}
mkdir -p logs runs
# keep a local copy of everything printed (PBS "-k oe" would leave it in the home directory)
exec > >(tee "$TOP/logs/mpitest-$TOOL-$JID.log") 2>&1

apptainer exec --cleanenv -B /reannz,"$TOP" "$SIFS/$TOOL/bisicles-deps.sif" \
  mpicc "$TOP/mpitest/mpitest.c" -o "$TOP/mpitest/mpitest_$TOOL" || { echo "FAIL: compile"; exit 1; }

( export TOOL NODES=2 PPN=4 REPEAT=1 RUN_TIMEOUT=60 VSUF=_mpitest \
         EXE="$TOP/mpitest/mpitest_$TOOL" ARGS=""
  source "$TOP/pbs/run_common.sh" ) >/dev/null 2>&1

W=$TOP/runs/${TOOL}_2node-${JID}_mpitest
echo "#### $TOOL: 2 nodes x 4 ranks"
grep -v "bound to" "$W/rep1.out" | head -20
hosts=$(grep -oE "^rank [0-9]+/[0-9]+ on .*" "$W/rep1.out" | awk '{print $4}' | sort -u | wc -l)
nranks=$(grep -cE "^rank [0-9]+/[0-9]+ on " "$W/rep1.out")
if [ "$hosts" = 2 ] && [ "$nranks" = 8 ] && grep -qE "allreduce=28 \(expect 28\) ring ok" "$W/rep1.out"; then
  echo "PASS: $nranks ranks on $hosts hosts, allreduce correct"
else
  echo "FAIL: $nranks ranks on $hosts hosts (want 8 ranks on 2 hosts and allreduce=28); see $W/rep1.out, rep1.err, wrapper.log, pbsdsh.log"
  grep -iE "error|abort|fail" "$W/rep1.err" | head -5
  exit 1
fi
