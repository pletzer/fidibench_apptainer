# Tutorial: running an MPI code from Apptainer images over several nodes

*Worked example: FIDIBench `upwindMpiCxx`, built twice — GCC + Open MPI and Intel oneAPI + Intel MPI — and run on the Cascade cluster (PBS Pro). 3 December 2026.*

This is the beginner's version of the [technical report](report.tex). It explains **why** each step is needed, then walks through it. By the end you will have run the same MPI program on two nodes with both MPI flavours and checked that it really used both nodes.

**You should already know:** how to log in to a cluster, edit a file, and submit a batch job. You do *not* need to know MPI internals or Apptainer.

## How this tutorial is organised

The material is split by how widely it applies, so you know what to carry over to another machine.

| Part | Applies to | Contents |
|---|---|---|
| **[A. All platforms](#part-a--all-platforms)** | any cluster, any scheduler | the concepts, building inside an image, the smoke test, MPI pinning options, reading results, debugging habits |
| **[B. PBS Pro specific](#part-b--pbs-pro-specific)** | clusters running PBS (Cascade, and others) | the job header, the node list, replacing ssh with `pbsdsh`, the launch scripts |
| **[C. Cascade specific](#part-c--cascade-specific)** | the Cascade machine only | hardware numbers, rank counts, the InfiniBand provider fix, local paths, measured results |

Each part uses the same sequence of steps (build, placement, smoke test, launch, results, troubleshooting), so a step in Part B or C refers back to the step with the same name in Part A.

On a **Slurm** site (e.g. Mahuika) Part A should carry over unchanged; Part B would be replaced by a Slurm equivalent, which has not been written or tested here; Part C would be replaced by that machine's own numbers.

---

# Part A — All platforms

## A1. The ideas in five minutes

**MPI** runs one program as many copies ("ranks") that talk to each other. A launcher (`mpiexec`, also called `mpirun`) starts the copies, on one node or several.

**Apptainer** packages a program and all its libraries (compiler, MPI, …) into a single file, an *image* (`.sif`). Programs run "inside" the image see the image's software, not the host's. This makes builds reproducible: one image per toolchain.

In this tutorial there are two images:

| Image | Compiler | MPI | Launcher |
|---|---|---|---|
| `sifs/gcc/bisicles-deps.sif` | GCC | Open MPI 5.0.11 | `mpiexec` |
| `sifs/oneapi/bisicles-deps.sif` | icpx (oneAPI) | Intel MPI 2021.19 | `mpiexec` |

Both images provide `mpiexec` (the launcher name given by the MPI standard), so the same command name is used throughout. In the Open MPI image `mpiexec` is simply a link to `mpirun`; in the Intel MPI image it is the Hydra launcher itself, and `mpirun` is only a wrapper script around it.

**The scheduler** (PBS, Slurm, …) gives you a job that starts on the first of your nodes, together with a list of all your nodes.

### The multi-node problem

Normally `mpiexec` starts ranks on other nodes by **logging in with ssh**. With containers this breaks for two reasons:

1. Many clusters forbid ssh between compute nodes.
2. Even where it works, the new ssh session lands *outside* the container, with the host's software instead of the image's MPI.

So **something other than ssh must start the MPI daemon, inside the container, on every node.** How you do that depends on the scheduler (Part B for PBS).

### Two ways to use MPI with a container, and which one this tutorial takes

| | **Hybrid model** | **Contained model (this tutorial)** |
|---|---|---|
| Who launches | the *host's* `mpiexec`/`srun`, outside the container | `mpiexec` *inside* the container |
| Which MPI libraries run | the image's MPI, which must be compatible with the host's launcher (same MPI family and version, or the host MPI bind-mounted in) | the image's MPI only |
| Network and node-local drivers | those of the host MPI, tuned by the site | whatever the image carries; you must check them (below) |
| Main advantage | usually the best-tuned transport; the scheduler starts every rank directly | the image is self-contained and independent of the host's MPI |
| Main cost | image and host MPI must match; breaks when the site upgrades | you must make the image's MPI find and use the fast hardware |

The tutorial uses the **contained model**, so the problem it solves is only *how to start the daemons on the other nodes*: the `pbsdsh` wrapper of Part B does that, and nothing more. It does **not** make the containerised MPI use the fast network. That has to be arranged separately, as follows.

**This tutorial did not compare against the hybrid model.** The measurements in Part C show that both images scale 1.8–2.1× from one to two nodes and agree within about 5%, but that does not prove either is as fast as a site-tuned host MPI. If you need the last bit of performance, run your own comparison.

### Making the containerised MPI use the fast transports

The image's MPI selects transports at run time from what it can see, so the image must provide the right libraries and the host must expose the right devices.

* **Across nodes (most important):**
  * The InfiniBand device files in `/dev/infiniband` must be visible in the container (Apptainer exposes `/dev` entries by default here).
  * The image needs UCX and/or libfabric built with the matching user-space InfiniBand drivers (`rdma-core`/`mlx5`, `verbs`). Without them the MPI quietly falls back to TCP over Ethernet, which runs but is far slower.
  * Select the transport explicitly rather than trusting auto-detection: Open MPI `--mca pml ucx --mca btl ^openib,tcp` (this forbids the TCP fallback); Intel MPI `I_MPI_FABRICS=shm:ofi` plus `FI_PROVIDER=<provider>`.
  * Then **verify it**: `I_MPI_DEBUG=5` names the libfabric provider; for Open MPI, a run that fails with the TCP excluded tells you UCX could not initialise (it won't silently go slow). A bandwidth or latency test between two nodes is the real check: `mpitest/mpibench.c` with the jobs `pbs/bench_net_1node.pbs` and `pbs/bench_net_2node.pbs` (Part B, step B6b) does this, and also runs a deliberate TCP control so you can see what the slow path looks like. The OSU micro-benchmarks do the same job if you have them.
* **Inside a node:**
  * Both MPIs use shared memory between ranks on the same node (`shm` in Intel MPI, UCX or the shared-memory component in Open MPI). Because the container shares the host's kernel and `/dev/shm`, this normally works without extra steps.
  * Single-copy mechanisms (CMA/XPMEM/knem) that speed up large messages may be restricted by container namespaces or by a kernel module the image cannot reach. If large intra-node messages are slow, investigate this.
* **What was and was not checked on Cascade:** the inter-node transport was selected explicitly (UCX for Open MPI, libfabric `verbs` for Intel MPI) and for Intel MPI the provider was checked in the `I_MPI_DEBUG` output (the Open MPI run excludes TCP, but I did not record a separate confirmation that UCX used InfiniBand). Both toolchains scaled well. Afterwards a point-to-point bandwidth and latency test was run (section C6b): it confirms InfiniBand between nodes for both toolchains. It also shows that UCX has shared-memory and CMA transports available inside the node; for Intel MPI the intra-node transport is not named in its output.

## A2. Prerequisites and conventions

* An account and project on your cluster, and the two `.sif` images.
* The code: FIDIBench, cloned as described below.
* The scripts from this repository's `cascade/` directory: `pbs/` and `mpitest/`.

Throughout, `$TOP` is the directory you submit jobs from. It contains `pbs/`, `mpitest/` and the clone `fidibench/`. Set it up once:

```bash
export TOP=/path/to/your/working/directory     # choose any directory you own
mkdir -p $TOP && cd $TOP
git clone https://github.com/pletzer/fidibench.git
cp -r /path/to/fidibench_apptainer/cascade/pbs /path/to/fidibench_apptainer/cascade/mpitest .   # this repository's scripts
mkdir -p logs runs
```

Then name the toolchain and its image. `TOOL` is `gcc` (Open MPI) or `oneapi` (Intel MPI); the rest of the tutorial uses these variables:

```bash
export TOOL=gcc                                         # or: oneapi
export SIFS=/path/to/sifs                              # directory holding the images, one sub-directory per toolchain
export SIF=$SIFS/$TOOL/bisicles-deps.sif               # the image for that toolchain
export SRC=$TOP/fidibench BLD=$TOP/build-$TOOL          # source tree and one build directory per toolchain
```

(`pbs/build.pbs` and `pbs/run_common.sh` set `SIF`, `SRC` and `BLD` themselves; the `SIF=` line near the top of each must be edited to point at your images.)

Two Apptainer habits appear in every command:

* **`--cleanenv`** — by default Apptainer copies your host environment variables into the container, which can confuse the container's MPI. `--cleanenv` starts with a clean slate; you then pass explicitly only what is needed (with `--env NAME=value`).
* **`-B <dir>` (bind mount)** — the container only sees directories you bind into it. *Anything the container must read or write must be bound.* A missing bind is the most common cause of "file not found" inside a container.
  **Additional directories may be required.** Besides the working directory, bind anything your paths lead to. In particular, if `$TOP`, the images or the source are reached through a **symbolic link** (for example a path under your home directory that points into a project file system), the link is visible inside the container but its *target* is not, and you get "file not found" or a dangling link. Bind the file system that holds the target as well. On Cascade that was `-B /reannz`. Use a comma-separated list for several: `-B /reannz,"$TOP"`. Find out where a path really lives with `readlink -f <path>`.

## A3. Step 1 — Build the code inside each image

Compile *inside* the image so the code is linked against that image's MPI. The core of the build is the same on every cluster:

```bash
mkdir -p "$BLD"
apptainer exec --cleanenv -B /reannz,"$TOP" "$SIF" bash -c "
  cd $BLD
  cmake $SRC -DCMAKE_BUILD_TYPE=Release -DOPT_FLAGS='<your optimisation flags>'
  make -j16 upwindMpiCxx
"
```

* `apptainer exec IMAGE COMMAND` runs `COMMAND` inside the image.
* Use one build directory per toolchain (`build-gcc`, `build-oneapi`); a binary built with one MPI must be run with that MPI.
* Choose `<your optimisation flags>` for the CPU of your machine (Part C gives Cascade's).
* `-B /reannz,"$TOP"` binds two things: `/reannz` (needed on Cascade because of a symbolic link, see A2) and your working directory. On another cluster replace `/reannz` with the file system your links point to, or drop it if you have no links.
* `SRC`, `BLD` and `SIF` are the variables set in A2. Because they are expanded by your shell *before* `apptainer` starts, they must be exported (or set) in the shell that runs this command, and the directories must be under a path you bound with `-B`.
* **No MPI compiler needs to be given to cmake.** Both images preset the compilers through the environment (`CXX=g++`/`CC=gcc` in the GCC image, `CXX=icpx`/`CC=icx` in the oneAPI image), and FIDIBench's `find_package(MPI)` then finds the MPI compiler wrapper on the image's `PATH`. On Cascade this gave `/opt/bisicles/openmpi/bin/mpicxx` in the GCC image and `/opt/intel/oneapi/mpi/2021.19/bin/mpiicpc` in the oneAPI image. Check what your build picked with `grep -E "^(CMAKE_CXX_COMPILER|MPI_CXX_COMPILER):" $BLD/CMakeCache.txt`. If your image doesn't preset the compilers, or has several MPIs installed, add `-DMPI_CXX_COMPILER=$(which mpicxx)` (inside the container) to pin it.

Run this from a batch job or an interactive allocation, not on the login node. Success: the executable `upwind/cxx/upwindMpiCxx` exists in the build directory.

## A4. Step 2 — Choose a placement

Decide how ranks are spread over nodes, sockets and cores, and **pin** them so the operating system cannot move them. For a benchmark you want:

* **Whole nodes**, so nobody else shares the memory bandwidth.
* **One rank per physical core** (not per hardware thread).
* **The same number of ranks on every node and on every socket.**
* **Ranks pinned to cores**, and a printout that proves it.

The MPI options that express this (the numbers are placeholders; Part C gives the values used on Cascade):

| Purpose | Open MPI (GCC image) | Intel MPI (oneAPI image) |
|---|---|---|
| Ranks per socket | `--map-by ppr:<N>:package` | `I_MPI_PIN_PROCESSOR_LIST=<core list>` |
| Pin each rank to a core | `--bind-to core` | `I_MPI_PIN=1` |
| Print the placement | `--report-bindings` | `I_MPI_DEBUG=5` |
| Fast network | `--mca pml ucx --mca btl ^openib,tcp` | `I_MPI_FABRICS=shm:ofi` (+ a libfabric provider) |

Use `lscpu` or `numactl -H` on a compute node to find your core numbering, number of sockets, and where hardware-thread siblings sit.

## A5. Step 3 — Smoke-test: does MPI really span two nodes?

**Do this before running the real application.** A broken multi-node setup often doesn't fail: it quietly runs everything on one node and looks "slow" or "hung". (This happened to us.)

`mpitest/mpitest.c` is a tiny program: every rank prints its number and host name, then does an `MPI_Allreduce` and a ring exchange. Build it once with each image's MPI compiler. `mpicc` exists in both images (in the oneAPI image it wraps `icx`), so one loop covers both toolchains. `SIFS` is the directory holding the images (set in A2):

```bash
for t in gcc oneapi; do
  apptainer exec --cleanenv -B /reannz,"$TOP" "$SIFS/$t/bisicles-deps.sif" \
    mpicc "$TOP/mpitest/mpitest.c" -o "$TOP/mpitest/mpitest_$t"
done
```

Run it on 2 nodes × 4 ranks (the scheduler-specific way is in Part B). **A correct result shows ranks on two different host names and a matching allreduce:**

```
rank 0/8 on node01
rank 1/8 on node01
...
rank 4/8 on node02          <-- a second host: good
...
allreduce=28 (expect 28) ring ok, recv=7
```

If every rank shows the same host, the multi-node launch is wrong — see A8.

## A6. Step 4 — Launch the real run

The launch has a fixed structure on any scheduler:

1. The job script runs `apptainer exec … <image> bash -c "<launcher command>"` **on the first node**, so `mpiexec` itself is inside the container.
2. The launcher is told to start its per-node daemons with a **scheduler-specific mechanism instead of ssh** (Part B for PBS).
3. Placement and network options from A4 are added.
4. The run is repeated several times (`REPEAT`, default 5), because timings are noisy.

Two launcher-specific facts that hold everywhere:

* **Open MPI 5** takes the ssh replacement as `--prtemca plm_ssh_agent <script>`, and `--prtemca plm_ssh_no_tree_spawn 1` makes the first node start every daemon directly.
* **Intel MPI** takes it as `-bootstrap ssh -bootstrap-exec <script>`. Because Intel MPI notices it runs in a container, it prefixes remote commands with `singularity exec <image>`, which doesn't exist inside the image. Either strip those three words in your script, or run with `env -u SINGULARITY_CONTAINER -u APPTAINER_CONTAINER`.

Also run with `ulimit -s unlimited` inside the container, as this code needs a large stack.

## A7. Step 5 — Read the results

What to check, **in this order**:

1. The launcher's exit status is 0 for each repeat.
2. `Check sum` is **1** (the application's built-in correctness test).
3. The placement report shows ranks on *all* nodes and the expected pinning, and the network is the fast fabric (UCX for Open MPI; the provider named in `I_MPI_DEBUG` output for Intel MPI).
4. Only then look at `times min/max/avg`; use the *max* (slowest rank) as the run time.

Individual repeats are noisy (the slowest can be about 2× the fastest, even on exclusive nodes), so judge by min and median over several repeats, never by a single run.

## A8. Step 6 — Troubleshooting (general)

| Symptom | Likely cause | Fix |
|---|---|---|
| Job is slow or hangs; all ranks print the same host | the launcher started every daemon on the first node | inspect the ssh-replacement script and its log (see Part B) |
| `singularity: command not found` (Intel MPI) | Intel MPI added a `singularity exec` prefix | strip it, or unset `SINGULARITY_CONTAINER` / `APPTAINER_CONTAINER` |
| `ssh: connect … refused` / `Permission denied` | launcher isn't using your replacement | check `--prtemca plm_ssh_agent` (Open MPI) or `-bootstrap-exec` (Intel MPI) |
| Cannot find the executable or input in the container | directory not bind-mounted, or reached through a symbolic link whose target is not bound | add `-B <dir>`; for a link, bind the file system holding its target (`readlink -f <path>`; `-B /reannz` on Cascade) |
| Slow run, low bandwidth | fell back to TCP | confirm UCX / the libfabric provider in the logs |
| Segfault or NaN check sum | application limits (e.g. grid size) | see the application notes; Part C lists what was found for `upwindMpiCxx` |

**Debugging habit:** change one thing at a time, and test small first — hello-world on 2 nodes (≤ 8 ranks), then the application on a tiny grid, then full size. Each stage would have caught the problems above immediately.

## A9. Adapting this to your own code

1. Build your code inside the image whose MPI you will run with (A3).
2. Decide placement and pinning for your machine (A4).
3. Keep the three essentials: `mpiexec` **inside** the container, **a scheduler-aware replacement for ssh**, and the **fast network selected explicitly**.
4. Always run a host-name hello-world before trusting a multi-node result (A5).

---

# Part B — PBS Pro specific

Everything here depends on PBS Pro being the scheduler. On Slurm the equivalents would be `sbatch`/`#SBATCH`, `$SLURM_JOB_NODELIST`, and `srun` in place of `pbsdsh`; this has not been tried here.

## B1. Concepts: node list and `pbsdsh`

PBS runs your script on the first node and writes the list of your nodes to the file `$PBS_NODEFILE`. **Each host appears once per requested MPI process**, so with 128 ranks per node the file has 128 lines for node 1, then 128 for node 2.

`pbsdsh` is PBS's own "run this command on that node" tool. We use it as the replacement for ssh:

```
PBS job starts on node 1
 └─ apptainer exec image.sif  ──►  mpiexec runs INSIDE the container
        │
        └─ to start the daemon on node 2, mpiexec calls our wrapper script instead of ssh
               └─ wrapper:  pbsdsh -n <line> -- apptainer exec image.sif <daemon command>
                                        │
                                        └─ node 2 now runs the MPI daemon, also inside the container
```

## B2. Step 1 — Building as a PBS job

`pbs/build.pbs` wraps the build of A3 in a PBS job:

```bash
qsub -v TOOL=gcc    pbs/build.pbs     # -> build-gcc/upwind/cxx/upwindMpiCxx
qsub -v TOOL=oneapi pbs/build.pbs     # -> build-oneapi/upwind/cxx/upwindMpiCxx
```

Monitor with `qstat -u $USER`, then read `logs/build-gcc.log`. Edit the `SIF=` line to point at your images and `#PBS -P` to your project.

## B3. Step 2 — Requesting nodes and ranks

Each job is a short header that loads a shared body, `run_common.sh`:

```bash
#!/bin/bash
#PBS -N fidi-gcc-2n
#PBS -P <your project>
#PBS -l select=2:ncpus=384:mpiprocs=128:mem=400gb
#PBS -l place=scatter:excl
#PBS -l walltime=00:20:00
#PBS -k oe
export TOOL=gcc NODES=2
source "${PBS_O_WORKDIR}/pbs/run_common.sh"
```

| Line | Meaning |
|---|---|
| `select=2:ncpus=384:mpiprocs=128` | 2 nodes, all hardware threads of each, 128 MPI ranks per node (the numbers are Cascade's; see Part C) |
| `place=scatter:excl` | different nodes, not shared with other jobs |
| `export TOOL=gcc NODES=2` | tell the shared body which image and how many nodes |

## B4. Step 3 — Running the smoke test

```bash
qsub mpitest/pbs/mpitest_gcc.pbs
qsub mpitest/pbs/mpitest_oneapi.pbs
```

Each job requests 2 nodes with 4 ranks each, compiles `mpitest.c` in its image (A5), runs it through the same `pbsdsh` launcher as the application, and ends with a `PASS` or `FAIL` line: PASS means 8 ranks ran on two different hosts and the allreduce was correct. The full output is saved in `logs/mpitest-<tool>-<jobid>.log`. (`pbs/debug_mpitest.pbs` is an older job that runs both toolchains without the PASS/FAIL check.)

## B5. Step 4 — The launch, piece by piece

`run_common.sh` does the following, in order.

### B5.1 Build the host list

```bash
awk '!s[$1]++{print $1}' "$PBS_NODEFILE" | sed 's/\..*//' > "$W/hosts"
```

This keeps one line per host (the order matters, see the trap below). Open MPI also gets a hostfile with `slots=128`.

### B5.2 Write the ssh replacement (the wrapper)

The script generates `pbsdsh_exec.sh`. `mpiexec` calls it as `wrapper [ssh options] HOST command…`. The wrapper finds HOST in the node file and runs the command there through `pbsdsh`, wrapped in `apptainer exec` so it runs inside the container on that node:

```bash
exec /opt/pbs/bin/pbsdsh -n $((idx-1)) -- apptainer exec --cleanenv -B $TOP --pwd $W $SIF bash -c "$*"
```

**Trap — `pbsdsh -n` takes a *line number of `$PBS_NODEFILE`*, not a node number.** With 128 ranks per node, the second host starts at line 129 (`-n 128`), not line 1. Using `-n 1` silently starts the second daemon on the *first* node again, and all ranks then run on one node, oversubscribed. The wrapper therefore searches for the first line matching the host name. (This is what made our first "2-node" jobs hang.)

The wrapper also strips Intel MPI's `singularity exec <image>` prefix (A6).

### B5.3 Give the container what `pbsdsh` needs

`pbsdsh` talks to the PBS daemon on the node. Inside the container it needs:

* the binary and libraries: `-B /opt/pbs`
* the authentication area: `-B /var/spool/pbs/aux`
* PBS variables: `PBS_JOBID PBS_JOBCOOKIE PBS_NODENUM PBS_TASKNUM PBS_MOMPORT PBS_ENVIRONMENT PBS_NODEFILE`

Since `--cleanenv` removed the environment, pass them back with `--env NAME=value`. (The paths `/opt/pbs` and `/var/spool/pbs/aux` are site-specific; check yours.)

### B5.4 Run the launcher inside the container

```bash
apptainer exec --cleanenv -B $TOP -B /opt/pbs -B /var/spool/pbs/aux \
   --pwd $W  --env PBS_JOBID=... (etc.)  $SIF  bash -c "ulimit -s unlimited; $LAUNCH"
```

where `$LAUNCH` is the `mpiexec` command of Part C, with the wrapper given as the ssh replacement:

| | Open MPI | Intel MPI |
|---|---|---|
| Replace ssh | `--prtemca plm_ssh_agent pbsdsh_exec.sh --prtemca plm_ssh_no_tree_spawn 1` | `-bootstrap ssh -bootstrap-exec pbsdsh_exec.sh` |

The job scripts in `pbs/` bind only `$TOP` (plus the two PBS directories), and ran correctly on Cascade because `$PBS_O_WORKDIR` is already the real path. If your paths go through symbolic links, add the extra bind (`-B /reannz,$TOP` on Cascade) to the `apptainer exec` lines in `build.pbs`, `run_common.sh` and the wrapper, as described in A2.

## B6. Step 5 — Submitting and finding the output

```bash
qsub pbs/run_gcc_1node.pbs
qsub pbs/run_gcc_2node.pbs
qsub pbs/run_oneapi_1node.pbs
qsub pbs/run_oneapi_2node.pbs
```

Override the problem size without editing files:

```bash
qsub -v NUMCELLS=384,NSTEPS=5,REPEAT=1 pbs/run_gcc_2node.pbs
```

| Where | What |
|---|---|
| `logs/run-<tool>_<N>node-<jobid>.log` | summary: exit code, timing and check-sum lines |
| `runs/<tool>_<N>node-<jobid>/rep<k>.out` / `.err` | full stdout / stderr of repeat *k* |
| `logs/mpitest-<tool>-<jobid>.log`, `logs/bench-<intra\|inter>-<jobid>.log` | everything the smoke-test and benchmark jobs print, including the `PASS`/`FAIL` line and the results tables |
| `runs/…/wrapper.log`, `pbsdsh.log` | what the launcher asked of the wrapper — **start here if a multi-node job hangs** |

Then apply the checklist of A7.

**Where the job's own stdout/stderr goes:** the headers use `#PBS -k oe`, which makes PBS keep the job's output files in your **home directory** (named `<jobname>.o<jobid>` and `.e<jobid>`), not where you submitted from. The scripts therefore also write their own copy under `logs/` with `tee`, as listed above, so you don't need to look in your home directory. To make PBS return the files to the submission directory instead, remove the `-k oe` line (you then cannot `tail` them while the job runs).

## B6b. Step 5b — Measuring latency and bandwidth

To measure the transports instead of inferring them, submit the two benchmark jobs:

```bash
qsub pbs/bench_net_1node.pbs     # 2 ranks on one node: shared memory
qsub pbs/bench_net_2node.pbs     # 1 rank on each of 2 nodes: the network, plus a TCP control
```

`pbs/bench_net.sh` compiles `mpitest/mpibench.c` inside each image and launches it with the same `pbsdsh` machinery as the application. The output (in the job's output file) is a table of one-way latency and streaming bandwidth against message size, preceded by a line naming the host of each rank, and followed by "transport evidence": the UCX transport list for Open MPI or the libfabric provider and NIC pinning for Intel MPI. The 2-node job also runs Open MPI forced onto TCP as a control. `run_common.sh` takes the optional overrides `PIN_LIST` and `MAP_ARGS` so that the benchmark can pin its ranks differently from the application.

## B7. Step 6 — Troubleshooting (PBS)

| Symptom | Likely cause | Fix |
|---|---|---|
| "2-node" job is slow or hangs; all ranks print the same host | wrapper started the second daemon on node 1 (`pbsdsh -n` index wrong) | check `wrapper.log` / `pbsdsh.log`; make sure `-n` is a *line number* in `$PBS_NODEFILE` |
| `pbsdsh` fails inside the container | missing bind mount or PBS variable | add `-B /opt/pbs -B /var/spool/pbs/aux` and the `--env PBS_…` variables |

## B8. Adapting to your own code (PBS)

Copy `pbs/run_gcc_2node.pbs`; change the `#PBS` header and `NODES`. In `run_common.sh` change `SIF`, `EXE`, `ARGS` and the `PPN` / placement options to suit your code and machine.

## B9. Cheat sheet

```bash
qsub -v TOOL=gcc pbs/build.pbs ; qsub -v TOOL=oneapi pbs/build.pbs   # build
qsub pbs/debug_mpitest.pbs                                            # smoke test
qsub pbs/run_{gcc,oneapi}_{1,2}node.pbs                               # production runs
qstat -u $USER ;  tail -f logs/run-gcc_2node-<jobid>.log              # monitor
qsub pbs/bench_net_1node.pbs ; qsub pbs/bench_net_2node.pbs           # latency/bandwidth: intra-node, inter-node
```

---

# Part C — Cascade specific

Everything here is a number or a fix found on the Cascade cluster. Expect to replace it on another machine.

## C1. The machine

| Property | Cascade node (`xd225v*`) |
|---|---|
| CPUs | 2 × AMD EPYC 9654, 96 cores each = 192 cores |
| Hardware threads | 384 (SMT: core *i* and *i*+192 are siblings) |
| NUMA | one per socket |
| Network | one 200 Gb/s NDR InfiniBand port (`mlx5_0`) |
| ssh between compute nodes | refused (hence Part B's `pbsdsh` wrapper) |

Other local settings: project code `reannz40001` (`#PBS -P`), image location `…/ASP/sifs/<tool>/bisicles-deps.sif` (the `SIF=` line in `build.pbs` and `run_common.sh`), and the PBS paths `/opt/pbs` and `/var/spool/pbs/aux`.

## C2. Step 1 — Build flags

Use `-O3 -march=znver4` for the EPYC 9654 (Zen 4): `-DOPT_FLAGS='-O3 -march=znver4'` in A3.

## C3. Step 2 — Placement and rank count

* Whole nodes: `select=N:ncpus=384:mpiprocs=128:mem=400gb`, `place=scatter:excl`.
* **128 ranks per node**, 64 per socket, one per physical core; the 64 remaining cores per node are idle.
* **Why 128 and not 192:** `upwindMpiCxx` needs a grid size that is a power of two. With `-numCells` 768, 960 or 1152 it segfaulted at every rank count tried (96, 128, 192), and 192³ and 576³ returned a NaN check sum; 384³ and 1024³ were correct. So the production runs use **1024³ cells, 10 steps**, and 128 ranks per node (256 on two nodes; decompositions 8×4×4 and 8×8×4). Memory is not the issue (1024³ needs about 17 GB).

The A4 options with Cascade's values:

| Purpose | Open MPI (GCC image) | Intel MPI (oneAPI image) |
|---|---|---|
| Ranks per socket | `--map-by ppr:64:package` | `I_MPI_PIN_PROCESSOR_LIST=0-63,96-159` |
| Pin | `--bind-to core` | `I_MPI_PIN=1` |
| Report | `--report-bindings` | `I_MPI_DEBUG=5` |

Cores 0–95 are socket 0 and 96–191 are socket 1. A plain `compact` pin in Intel MPI would put 96 ranks on socket 0 first and only 32 on socket 1, hence the explicit core list.

## C4. Step 3 — Smoke-test output

Expect host names like `xd225v01` and `xd225v02` in the `mpitest` output (A5).

## C5. Step 4 — The two launch commands

**GCC / Open MPI:**

```bash
mpiexec --hostfile hostfile.ompi -n 256 \
  --map-by ppr:64:package --bind-to core --report-bindings \
  --prtemca plm_ssh_agent pbsdsh_exec.sh --prtemca plm_ssh_no_tree_spawn 1 \
  --mca pml ucx --mca btl ^openib,tcp  upwindMpiCxx -numCells 1024 -numSteps 10
```

**oneAPI / Intel MPI:**

```bash
export FI_PROVIDER=verbs I_MPI_PIN=1 I_MPI_PIN_PROCESSOR_LIST=0-63,96-159 \
       I_MPI_DEBUG=5 I_MPI_FABRICS=shm:ofi
mpiexec -hostfile hostfile.impi -n 256 -ppn 128 \
  -bootstrap ssh -bootstrap-exec pbsdsh_exec.sh  upwindMpiCxx -numCells 1024 -numSteps 10
```

**The InfiniBand provider fix:** Intel MPI's default `mlx` provider (UCX UD) crashed intermittently at 256 ranks (“UD endpoint … unhandled timeout”). Forcing `FI_PROVIDER=verbs` was stable in 5 of 5 repeats. Confirm the provider in the `I_MPI_DEBUG=5` output. On another cluster `mlx` may be fine, or may need a different choice.

## C6. Step 5 — Measured results

1024³ cells, 10 time steps, 5 repeats per configuration, slowest-rank wall time of the time loop, seconds:

| Toolchain | Nodes (ranks) | min | median | max |
|---|---|---|---|---|
| GCC + Open MPI | 1 (128) | 16.88 | 17.69 | 27.29 |
| | 2 (256) | 9.32 | 9.70 | 20.85 |
| oneAPI + Intel MPI | 1 (128) | 17.54 | 18.36 | 37.55 |
| | 2 (256) | 8.78 | 8.93 | 13.93 |

Every run gave check sum 1. Going from one to two nodes speeds the code up by about 1.8–2.1× (min / median speed-ups: 1.81 / 1.82 for GCC, 2.00 / 2.06 for oneAPI), and both toolchains are within about 5% of each other. The cause of the repeat-to-repeat spread was not found; the first repeat of a job is often the slowest.

*Not tried:* ranks are balanced across sockets but not across the 12 L3 cache domains (CCDs) of each socket; with 64 ranks per socket only 8 of 12 CCDs are used. Spreading ranks over all CCDs might help this memory-bound code.

## C6b. Step 5b — Measured latency and bandwidth

Run with `pbs/bench_net_1node.pbs` and `pbs/bench_net_2node.pbs` (jobs 8012391 and 8012392). **Each number is from a single run**, with the two ranks pinned to cores 0 and 1 of one socket (intra-node) or core 0 of each node (inter-node). Latency is half the ping-pong round trip; bandwidth is streaming with 32 messages in flight.

**Between two nodes (`xd225v224` and `xd225v226`):**

| | Latency, 1 B (µs) | Bandwidth, 32 KiB | 256 KiB | 16 MiB (GB/s) | Transport reported |
|---|---|---|---|---|---|
| GCC + Open MPI (UCX) | 1.34 | 21.4 | 24.2 | 24.8 | `rc_mlx5/mlx5_0:1` |
| oneAPI + Intel MPI (`verbs`) | 1.9–2.1 | 17.5 | 20.1 | 21.6 | `verbs;ofi_rxm`, NIC `mlx5_0` |
| *Control: Open MPI on TCP* | 18 | 1.6 | 2.6 | 3.4 | (TCP sockets) |

* Both real runs use InfiniBand. 24.8 GB/s is essentially the 200 Gb/s line rate. The TCP control has about 13× the latency and 7× less bandwidth, so a silent fall-back to TCP would be obvious. The network interface used by the TCP control was not recorded.
* Intel MPI is about 20% lower in streaming bandwidth, and clearly slower in large-message ping-pong (1252 µs against 683 µs for 16 MiB). The application runs (C6) did not show a difference of that size, but this is a reason not to assume the two stacks are equivalent.

**Inside one node (two ranks on one socket):**

| | Latency, 1 B (µs) | Bandwidth, 4 KiB (GB/s) | 256 KiB | 16 MiB | Transport reported |
|---|---|---|---|---|---|
| GCC + Open MPI (UCX) | 0.16 | 12.9 | 27.1 | 23.1 | `sysv` (shared memory) and `cma`, available |
| oneAPI + Intel MPI | 0.16–0.22 | 8.3 | 11.6 | 12.2 | not named in the output |

* UCX lists shared memory (`sysv`) and CMA among its intra-node transports, so single-copy transfers are not blocked by the container here. The 256 KiB peak is probably a cache effect.
* Intel MPI gets about half of Open MPI's large-message intra-node bandwidth. The cause was not investigated.

*Limits:* one run each, one core pair, no cross-socket pair, no repeats, and no comparison against a host MPI (the hybrid model of A1).

## C7. Step 6 — Troubleshooting (Cascade)

| Symptom | Cause | Fix |
|---|---|---|
| Intel MPI crashes at 256 ranks with “UD endpoint … unhandled timeout” | default `mlx` provider | `FI_PROVIDER=verbs` |
| Segfault or NaN check sum with `-numCells` 192, 576, 768, 960, 1152 | `upwindMpiCxx` needs power-of-two grid sizes | use 1024 (384 was also correct) |
