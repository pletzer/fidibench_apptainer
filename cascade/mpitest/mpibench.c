/* Two-rank network benchmark: ping-pong latency and streaming bandwidth between rank 0 and rank 1.
   Run it with 2 ranks on one node (shared memory) or 1 rank on each of 2 nodes (network).
   The first output line gives the host of each rank, so the placement is proven, not assumed. */
#include <mpi.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#define WIN 32                                   /* messages in flight in the bandwidth test */
int main(int argc, char **argv) {
  MPI_Init(&argc, &argv);
  int r, n; MPI_Comm_rank(MPI_COMM_WORLD, &r); MPI_Comm_size(MPI_COMM_WORLD, &n);
  if (n != 2) { if (!r) fprintf(stderr, "need exactly 2 ranks, got %d\n", n); MPI_Finalize(); return 1; }
  char h[64] = "", h1[64] = ""; gethostname(h, 64);
  if (r == 1) MPI_Send(h, 64, MPI_CHAR, 0, 9, MPI_COMM_WORLD);
  else MPI_Recv(h1, 64, MPI_CHAR, 1, 9, MPI_COMM_WORLD, MPI_STATUS_IGNORE);

  const size_t sizes[] = {1, 8, 64, 512, 4096, 32768, 262144, 2097152, 16777216};   /* bytes */
  const int nsizes = sizeof sizes / sizeof *sizes;
  const size_t maxs = sizes[nsizes - 1];
  char *buf = malloc(maxs), *wbuf = malloc(maxs * WIN);   /* touch the memory so pages are really mapped */
  memset(buf, 1, maxs); memset(wbuf, 2, maxs * WIN);

  if (!r) printf("# rank0 on %s, rank1 on %s (%s)\n# bytes  latency_us(half round trip)  bandwidth_GB/s(%d messages in flight)\n",
                 h, h1, strcmp(h, h1) ? "different nodes" : "same node", WIN);
  for (int j = 0; j < nsizes; j++) {
    size_t s = sizes[j];
    int it = s <= 4096 ? 2000 : s <= 262144 ? 200 : 20, warm = it / 10 + 2;
    double t0 = 0;
    for (int i = 0; i < it + warm; i++) {                      /* ping-pong -> latency */
      if (i == warm) { MPI_Barrier(MPI_COMM_WORLD); t0 = MPI_Wtime(); }
      if (r == 0) { MPI_Send(buf, s, MPI_CHAR, 1, 1, MPI_COMM_WORLD); MPI_Recv(buf, s, MPI_CHAR, 1, 1, MPI_COMM_WORLD, MPI_STATUS_IGNORE); }
      else        { MPI_Recv(buf, s, MPI_CHAR, 0, 1, MPI_COMM_WORLD, MPI_STATUS_IGNORE); MPI_Send(buf, s, MPI_CHAR, 0, 1, MPI_COMM_WORLD); }
    }
    double lat = (MPI_Wtime() - t0) / (2.0 * it) * 1e6;

    int rep = s <= 262144 ? 50 : 10; char ack = 0; MPI_Request q[WIN];
    for (int i = 0; i < rep + 2; i++) {                        /* WIN sends, then a 1-byte ack -> bandwidth */
      if (i == 2) { MPI_Barrier(MPI_COMM_WORLD); t0 = MPI_Wtime(); }
      if (r == 0) { for (int k = 0; k < WIN; k++) MPI_Isend(wbuf + k * s, s, MPI_CHAR, 1, 2, MPI_COMM_WORLD, &q[k]);
                    MPI_Waitall(WIN, q, MPI_STATUSES_IGNORE); MPI_Recv(&ack, 1, MPI_CHAR, 1, 3, MPI_COMM_WORLD, MPI_STATUS_IGNORE); }
      else        { for (int k = 0; k < WIN; k++) MPI_Irecv(wbuf + k * s, s, MPI_CHAR, 0, 2, MPI_COMM_WORLD, &q[k]);
                    MPI_Waitall(WIN, q, MPI_STATUSES_IGNORE); MPI_Send(&ack, 1, MPI_CHAR, 0, 3, MPI_COMM_WORLD); }
    }
    double bw = (double)s * WIN * rep / (MPI_Wtime() - t0) / 1e9;
    if (!r) { printf("%10zu %14.2f %14.2f\n", s, lat, bw); fflush(stdout); }
  }
  MPI_Finalize(); return 0;
}
