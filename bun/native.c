#define _POSIX_C_SOURCE 200809L
#include <zicomm/zicomm.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <sys/resource.h>
#include <unistd.h>
#define OK(x) assert((x)==ZICOMM_OK)
static unsigned char data[65536],wire[65560],rx[65536],tx[65560];
static long ns(void){
 struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
 return t.tv_sec*1000000000L+t.tv_nsec;
}
static int cmp(const void*a,const void*b){
 long d=*(const long*)a-*(const long*)b;return (d>0)-(d<0);
}
static void receive_all(int fd,size_t n){
 for(size_t i=0;i<n;){
  ssize_t got=read(fd,wire+i,n-i);assert(got>0);i+=got;
 }
}
int main(int argc,char**argv){
 assert(argc==4);
 int mode=atoi(argv[1]),len=atoi(argv[2]),N=atoi(argv[3]);
 assert(len>=0&&len<=65536&&N>0&&N<=1000000);
 zicomm_requirements a,b,c;
 OK(zicomm_session_requirements(128,&a));
 OK(zicomm_ingress_requirements(&b)); OK(zicomm_egress_requirements(&c));
 void *sa=malloc(a.size),*sb=malloc(b.size),*sc=malloc(c.size);
 zicomm_session*s;zicomm_ingress*i;zicomm_egress*o;
 OK(zicomm_session_init(sa,a.size,128,1,&s));
 OK(zicomm_ingress_init(s,sb,b.size,rx,sizeof rx,&i));
 OK(zicomm_egress_init(s,sc,c.size,tx,sizeof tx,&o));
 zicomm_stream k[128];
 int count=mode==3?N:1;
 assert(count<=128);
 for(int j=0;j<count;j++)OK(zicomm_stream_open(s,j+1,k+j));
 zicomm_header h={.stream_id=1,.version=1,.kind=2,.payload_len=len};
 long *times=calloc(N,sizeof(long));size_t used;uint32_t ev;
 zicomm_frame f;zicomm_commit m;
 if(mode==3){
  unsigned seed=12345,sizes[]={0,1,64,256,1024,4096,16384,65536},ids[128];
  for(unsigned r=0;r<8;r++){
   for(int j=0;j<N;j++)ids[j]=j+1;
   for(int j=N-1;j>0;j--){
    seed=1664525*seed+1013904223;
    unsigned l=seed%(j+1),v=ids[l];ids[l]=ids[j];ids[j]=v;
   }
   for(int j=0;j<N;j++){
    receive_all(len,24+sizes[r]);
    OK(zicomm_ingress_feed(i,wire,24+sizes[r],&used,&ev));
    assert(used==24+sizes[r]&&ev==ZICOMM_PENDING);
    OK(zicomm_ingress_accept(i,&f));
    assert(f.header.sequence==r&&f.header.stream_id==ids[j]&&f.payload.len==sizes[r]&&f.header.kind==2);
    for(unsigned l=0;l<sizes[r];l++)assert(f.payload.data[l]==(unsigned char)(ids[j]*31+r+l));
    OK(zicomm_ingress_settle(i));
   }
  }
  OK(zicomm_ingress_finish(i));
 }else for(int sample=-1;sample<5;sample++){
  clock_t cpu=clock();long start=ns();
  for(int j=0;j<N;j++){
   long t=ns();
   if(mode==0){assert(zicomm_abi_version()==ZICOMM_ABI_VERSION);}
   else if(mode==1){
    h.sequence=j;
    OK(zicomm_frame_encode(&h,data,len,wire,sizeof wire,&used));
    OK(zicomm_frame_decode(wire,used,&f));assert(f.header.sequence==(unsigned)j);
   }else{
    OK(zicomm_egress_prepare(o,k,2,0,data,len));OK(zicomm_egress_commit(o,&m));
    OK(zicomm_ingress_feed(i,m.bytes.data,m.bytes.len,&used,&ev));
    OK(zicomm_egress_settle(o));OK(zicomm_ingress_accept(i,&f));
    assert(f.header.sequence==m.sequence);OK(zicomm_ingress_settle(i));
   }
   times[j]=ns()-t;
  }
  long elapsed=ns()-start;double pct=1e11*(clock()-cpu)/CLOCKS_PER_SEC/elapsed;
  struct rusage u;getrusage(RUSAGE_SELF,&u);
  qsort(times,N,sizeof(long),cmp);
  if(sample>=0)printf("C,%s,%d,%d,%ld,%ld,%ld,%ld,%.2f,%ld,\n",
   mode==0?"version":mode==1?"codec":"session",len,N,elapsed,times[N/2],times[N*95/100],times[N*99/100],pct,u.ru_maxrss);
 }
 OK(zicomm_ingress_release(i));OK(zicomm_egress_release(o));
 for(int j=0;j<count;j++){
  OK(zicomm_stream_begin_close(s,k+j));OK(zicomm_stream_finish_close(s,k+j));OK(zicomm_stream_retire(s,k+j));
 }
 OK(zicomm_session_begin_close(s));OK(zicomm_session_finish_close(s));OK(zicomm_session_release(s));
 free(sa);free(sb);free(sc);free(times);
}
