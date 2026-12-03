# Tutorial: running an MPI code from Apptainer images over several nodes

*Worked example: FIDIBench `upwindMpiCxx` on the Cascade cluster (PBS Pro), built twice — GCC + Open MPI and Intel oneAPI + Intel MPI. 3 December 2026.*

This is the beginner's version of the [technical report](report.tex). It explains **why** each step is needed, then walks through it. By the end you will have run the same MPI program on two nodes with both MPI flavours and checked that it really used both nodes.

**You should already know:** how to log in to a cluster, edit a file, and submit a job with `qsub`. You do *not* need to know MPI internals or Apptainer.

---

## 1. The ideas in five minutes

**MPI** runs one program as many copies ("ranks") that talk to each other. A launcher (`mpirun` or `mpiexec`) starts the copies, on one node or several.

**Apptainer** packages a program and all its libraries (compiler, MPI, …) into a single file, an *image* (`.sif`). Programs run "inside" the image see the image's software, not the host's. This makes builds reproducible: one image per toolchain.

| Image | Compiler | MPI | Launcher |
|---|---|---|---|
| `sifs/gcc/bisicles-deps.sif` | GCC | Open MPI 5.0.11 | `mpirun` |
| `sifs/oneapi/bisicles-deps.sif` | icpx (oneAPI) | Intel MPI 2021.19 | `mpiexec` |

**PBS Pro** is the job scheduler. You ask for nodes; it gives you a job that runs on the first one, plus a list of all your nodes in the file `$PBS_NODEFILE`.

### The problem

Normally `mpirun` starts ranks on other nodes by **logging in with ssh**. On Cascade, ssh between compute nodes is refused. And even if it worked, the new ssh session would land *outside* the container, with the wrong MPI.

### The solution in one picture

```
PBS job starts on node 1
 └─ apptainer exec image.sif  ──►  mpirun runs INSIDE the container
        │
        └─ to start the daemon on node 2, mpirun calls our wrapper script instead of ssh
               └─ wrapper:  pbsdsh -n <line> -- apptainer exec image.sif <daemon command>
                                        │
                                        └─ node 2 now runs the MPI daemon, also inside the container
```

`pbsdsh` is PBS's own "run this command on that node" tool. We replace ssh with it. That is the whole trick; the rest of this tutorial is the details.

---

## 2. Prerequisites

* An account and project on Cascade (here the project is `reannz40001`; change `#PBS -P` to yours).
* The two `.sif` images.
* The code: `fidibench/` checked out in your working directory.
* The files from this repository's `cascade/` directory: `pbs/` (job scripts) and `mpitest/mpitest.c`.

Throughout, `$TOP` is the directory you submit jobs from (it contains `pbs/`, `fidibench/`, `mpitest/`). Update the `SIF=` line in `pbs/build.pbs` and `pbs/run_common.sh` to point at your images.

```bash
cd $TOP
mkdir -p logs runs
```

> **Why `--cleanenv` appears everywhere:** by default Apptainer copies your host environment variables into the container, which can confuse the container's MPI. `--cleanenv` starts the container with a clean slate; we then pass explicitly only what is needed.

---

## 3. Step 1 — Build the code inside each image

You compile *inside* the image so the code is linked against the image's MPI. `pbs/build.pbs` does it:

```bash
qsub -v TOOL=gcc    pbs/build.pbs     # -> build-gcc/upwind/cxx/upwindMpiCxx
qsub -v TOOL=oneapi pbs/build.pbs     # -> build-oneapi/upwind/cxx/upwindMpiCxx
```

The heart of the script:

```bash
apptainer exec --cleanenv -B "$TOP" "$SIF" bash -c "
  cd $BLD
  cmake $SRC -DCMAKE_BUILD_TYPE=Release -DOPT_FLAGS='-O3 -march=znver4'
  make -j16 upwindMpiCxx
"
```

* `apptainer exec IMAGE COMMAND` runs `COMMAND` inside the image.
* `-B "$TOP"` **bind-mounts** your project directory into the container. Without it the container cannot see your source or build directories. Rule of thumb: *anything the container must read or write must be bound.*
* `-march=znver4` optimises for Cascade's AMD EPYC 9654 CPUs.

Check with `qstat -u $USER`, then `cat logs/build-gcc.log`. You should see the executable listed at the end.

---

## 4. Step 2 — Understand the machine

Choose resource requests to match the hardware:

| Property | Cascade node |
|---|---|
| CPUs | 2 × AMD EPYC 9654, 96 cores each = 192 cores |
| Hardware threads | 384 (SMT: core *i* and *i*+192 are siblings) |
| NUMA | one per socket |
| Network | one 200 Gb/s InfiniBand port (`mlx5_0`) |

For benchmarking we want:

* **Whole nodes** (`place=scatter:excl`): nobody else shares memory bandwidth with us.
* **One rank per physical core**, pinned so the OS cannot move it.
* **Same number of ranks on every node and on both sockets.**

**One application quirk:** `upwindMpiCxx` needs a grid size that is a power of two. Other sizes (768, 960, 1152) crashed or gave NaN. So we use `-numCells 1024` and **128 ranks per node** (64 per socket); 192 would be the "full" count, but doesn't decompose nicely.

---

## 5. Step 3 — Smoke-test: does MPI really span two nodes?

**Do this before running the real application.** A broken multi-node setup often doesn't fail: it quietly runs everything on one node and looks "slow" or "hung". (This happened to us.)

`mpitest/mpitest.c` is a tiny program: every rank prints its number and host name, then does an `MPI_Allreduce` and a ring exchange. Build it with each image's MPI compiler (`mpicc` for Open MPI and `mpiicx` for Intel MPI are typical names; check what your images provide, as I did not record the exact commands used originally):

```bash
apptainer exec --cleanenv -B $TOP sifs/gcc/bisicles-deps.sif    mpicc  mpitest/mpitest.c -o mpitest/mpitest_gcc
apptainer exec --cleanenv -B $TOP sifs/oneapi/bisicles-deps.sif mpiicx mpitest/mpitest.c -o mpitest/mpitest_oneapi
```

Run it on 2 nodes × 4 ranks:

```bash
qsub pbs/debug_mpitest.pbs
```

Read the output. **A correct result shows ranks on two different host names and a matching allreduce:**

```
rank 0/8 on xd225v01
rank 1/8 on xd225v01
...
rank 4/8 on xd225v02        <-- a second host: good
...
allreduce=28 (expect 28) ring ok, recv=7
```

If every rank shows the same host, the multi-node launch is wrong — go to the troubleshooting section.

---

## 6. Step 4 — The job script, piece by piece

You submit a tiny header file, which loads the shared body `run_common.sh`:

```bash
#!/bin/bash
#PBS -N fidi-gcc-2n
#PBS -P reannz40001
#PBS -l select=2:ncpus=384:mpiprocs=128:mem=400gb
#PBS -l place=scatter:excl
#PBS -l walltime=00:20:00
#PBS -k oe
export TOOL=gcc NODES=2
source "${PBS_O_WORKDIR}/pbs/run_common.sh"
```

| Line | Meaning |
|---|---|
| `select=2:ncpus=384:mpiprocs=128` | 2 nodes, all 384 hardware threads each, 128 MPI ranks per node |
| `place=scatter:excl` | different nodes, not shared with other jobs |
| `export TOOL=gcc NODES=2` | tell the shared body which image and how many nodes |

Here is what `run_common.sh` does, in order.

### 6.1 Build the host list

```bash
awk '!s[$1]++{print $1}' "$PBS_NODEFILE" | sed 's/\..*//' > "$W/hosts"
```

`$PBS_NODEFILE` lists each host once **per MPI process** (128 lines for node 1, then 128 for node 2). This line keeps one line per host. Open MPI also gets a hostfile with `slots=128`.

### 6.2 Write the ssh replacement (the wrapper)

The script generates `pbsdsh_exec.sh`. `mpirun` calls it as `wrapper [ssh options] HOST command…`. The wrapper finds HOST in the node file and runs the command there through `pbsdsh`, wrapped in `apptainer exec` so it is inside the container on that node:

```bash
exec /opt/pbs/bin/pbsdsh -n $((idx-1)) -- apptainer exec --cleanenv -B $TOP --pwd $W $SIF bash -c "$*"
```

**Trap 1 — `pbsdsh -n` takes a *line number of `$PBS_NODEFILE`*, not a node number.** With 128 ranks per node, the second host starts at line 129 (`-n 128`), not line 1. Using `-n 1` silently starts the second daemon on the *first* node again. The wrapper therefore searches for the first line matching the host name.

**Trap 2 — Intel MPI prefixes remote commands with `singularity exec <image>`** when it notices it's in a container. That program doesn't exist inside the image, so the wrapper drops those three words.

### 6.3 Give the container what `pbsdsh` needs

`pbsdsh` talks to the PBS daemon on the node. Inside the container it needs:

* the binary and libraries: `-B /opt/pbs`
* the authentication area: `-B /var/spool/pbs/aux`
* PBS variables: `PBS_JOBID PBS_JOBCOOKIE PBS_NODENUM PBS_TASKNUM PBS_MOMPORT PBS_ENVIRONMENT PBS_NODEFILE`

Since `--cleanenv` removed the environment, they are passed back with `--env NAME=value`.

### 6.4 The launch commands

**GCC / Open MPI:**

```bash
mpirun --hostfile hostfile.ompi -n 256 \
  --map-by ppr:64:package --bind-to core --report-bindings \
  --prtemca plm_ssh_agent pbsdsh_exec.sh --prtemca plm_ssh_no_tree_spawn 1 \
  --mca pml ucx --mca btl ^openib,tcp  upwindMpiCxx -numCells 1024 -numSteps 10
```

| Option | Why |
|---|---|
| `--map-by ppr:64:package` | 64 ranks per socket, on every node |
| `--bind-to core` | pin each rank to a core |
| `--report-bindings` | prints where each rank landed (read it!) |
| `--prtemca plm_ssh_agent …` | **use our wrapper instead of ssh** |
| `--mca pml ucx` | use InfiniBand through UCX |
| `--mca btl ^openib,tcp` | don't fall back to slow TCP or old openib |

**oneAPI / Intel MPI:**

```bash
export FI_PROVIDER=verbs I_MPI_PIN=1 I_MPI_PIN_PROCESSOR_LIST=0-63,96-159 \
       I_MPI_DEBUG=5 I_MPI_FABRICS=shm:ofi
mpiexec -hostfile hostfile.impi -n 256 -ppn 128 \
  -bootstrap ssh -bootstrap-exec pbsdsh_exec.sh  upwindMpiCxx -numCells 1024 -numSteps 10
```

| Option | Why |
|---|---|
| `-bootstrap ssh -bootstrap-exec WRAPPER` | **use our wrapper instead of ssh** |
| `I_MPI_PIN_PROCESSOR_LIST=0-63,96-159` | cores 0–63 on socket 0, 96–159 on socket 1. (Plain `compact` would put 96 ranks on socket 0 and only 32 on socket 1.) |
| `I_MPI_FABRICS=shm:ofi` | shared memory within a node, InfiniBand (libfabric) between nodes |
| `FI_PROVIDER=verbs` | the default `mlx` provider crashed intermittently at 256 ranks (“UD endpoint … unhandled timeout”); `verbs` was stable in 5 of 5 repeats |
| `I_MPI_DEBUG=5` | print the chosen provider and pinning |

### 6.5 Run it inside the container

```bash
apptainer exec --cleanenv -B $TOP -B /opt/pbs -B /var/spool/pbs/aux \
   --pwd $W  --env PBS_JOBID=... (etc.)  $SIF  bash -c "ulimit -s unlimited; $LAUNCH"
```

So `mpirun`/`mpiexec` itself is in the container on node 1; the wrapper puts daemons in containers on the other nodes. The script repeats the run `REPEAT` times (default 5) and prints the timing lines.

---

## 7. Step 5 — Submit and read the results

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

Outputs:

| Where | What |
|---|---|
| `logs/run-<tool>_<N>node-<jobid>.log` | summary: exit code, timing and check-sum lines |
| `runs/<tool>_<N>node-<jobid>/rep<k>.out` / `.err` | full stdout / stderr of repeat *k* |
| `runs/…/wrapper.log`, `pbsdsh.log` | what the launcher asked of the wrapper — **start here if a multi-node job hangs** |

**What to check, in this order:**

1. `exit=0` for each repeat.
2. `Check sum` is **1** (the application's built-in correctness test).
3. In `rep1.err`, the binding report shows ranks on *both* nodes, and the fabric is InfiniBand (UCX for Open MPI; `verbs` in the `I_MPI_DEBUG` output for Intel MPI).
4. Only then look at `times min/max/avg`; use the *max* (slowest rank) as the run time.

Our results (1024³ cells, 10 steps, 5 repeats, seconds):

| Toolchain | Nodes (ranks) | min | median | max |
|---|---|---|---|---|
| GCC + Open MPI | 1 (128) | 16.88 | 17.69 | 27.29 |
| | 2 (256) | 9.32 | 9.70 | 20.85 |
| oneAPI + Intel MPI | 1 (128) | 17.54 | 18.36 | 37.55 |
| | 2 (256) | 8.78 | 8.93 | 13.93 |

Going from one to two nodes speeds the code up by about 1.8–2.1×, and both toolchains are within ~5% of each other. Single runs are noisy (the slowest repeat can be 2× the fastest), so judge by min/median, never by one run.

---

## 8. Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| "2-node" job is slow or hangs; all ranks print the same host | wrapper started the second daemon on node 1 (`pbsdsh -n` index wrong) | check `wrapper.log` / `pbsdsh.log`; make sure `-n` is a *line number* in `$PBS_NODEFILE` |
| `singularity: command not found` (Intel MPI) | Intel MPI added `singularity exec` prefix | drop those words in the wrapper (done) or run with `env -u SINGULARITY_CONTAINER -u APPTAINER_CONTAINER` |
| `pbsdsh` fails inside the container | missing bind mount or PBS variable | add `-B /opt/pbs -B /var/spool/pbs/aux` and the `--env PBS_…` variables |
| `ssh: connect … refused` / `Permission denied` | launcher not using the wrapper | check `--prtemca plm_ssh_agent` (Open MPI) or `-bootstrap-exec` (Intel MPI) |
| Intel MPI crashes with “UD endpoint … unhandled timeout” | default `mlx` provider | `FI_PROVIDER=verbs` |
| Segfault or NaN check sum with `-numCells 768` etc. | application needs power-of-two grids | use a power of two; 384 and 1024 were verified correct, 1024 is what we ran |
| Cannot find the executable / input in the container | directory not bind-mounted | add `-B <dir>` |
| Slow run, low bandwidth | fell back to TCP | confirm UCX / `verbs` in the logs |

**Debugging habit:** change one thing at a time, and test small first — hello-world on 2 nodes (≤ 8 ranks), then the application on a tiny grid, then full size. Each stage would have caught the problems above immediately.

---

## 9. Adapting this to your own code

1. Build your code inside the image whose MPI you will run with.
2. Copy `pbs/run_gcc_2node.pbs`; change the `#PBS` header and `NODES`.
3. In `run_common.sh`, change `SIF`, `EXE`, `ARGS`, and the `PPN` / placement options to suit your code and machine.
4. Keep the three essentials: `mpirun` **inside** the container, **`pbsdsh` wrapper instead of ssh**, **InfiniBand** selected explicitly.
5. Always run a host-name hello-world before trusting a multi-node result.

## 10. Cheat sheet

```bash
# build
qsub -v TOOL=gcc pbs/build.pbs ; qsub -v TOOL=oneapi pbs/build.pbs
# smoke test (2 nodes, hello + allreduce)
qsub pbs/debug_mpitest.pbs
# production runs
qsub pbs/run_{gcc,oneapi}_{1,2}node.pbs
# monitor
qstat -u $USER ;  tail -f logs/run-gcc_2node-<jobid>.log
```

| Concept | Open MPI (GCC image) | Intel MPI (oneAPI image) |
|---|---|---|
| Launcher | `mpirun` | `mpiexec` |
| Replace ssh | `--prtemca plm_ssh_agent SCRIPT` | `-bootstrap ssh -bootstrap-exec SCRIPT` |
| Pin ranks | `--map-by ppr:64:package --bind-to core` | `I_MPI_PIN_PROCESSOR_LIST=0-63,96-159` |
| Network | `--mca pml ucx` | `FI_PROVIDER=verbs`, `I_MPI_FABRICS=shm:ofi` |
| Show placement | `--report-bindings` | `I_MPI_DEBUG=5` |
