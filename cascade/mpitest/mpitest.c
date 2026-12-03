#include <mpi.h>
#include <stdio.h>
#include <unistd.h>
int main(int c,char**v){MPI_Init(&c,&v);int r,n;MPI_Comm_rank(MPI_COMM_WORLD,&r);MPI_Comm_size(MPI_COMM_WORLD,&n);
char h[64];gethostname(h,64);printf("rank %d/%d on %s\n",r,n,h);fflush(stdout);
double s=r,t;MPI_Allreduce(&s,&t,1,MPI_DOUBLE,MPI_SUM,MPI_COMM_WORLD);
double a=r,b;MPI_Sendrecv(&a,1,MPI_DOUBLE,(r+1)%n,0,&b,1,MPI_DOUBLE,(r+n-1)%n,0,MPI_COMM_WORLD,MPI_STATUS_IGNORE);
if(r==0){printf("allreduce=%g (expect %g) ring ok, recv=%g\n",t,n*(n-1)/2.0,b);fflush(stdout);}
MPI_Finalize();return 0;}
