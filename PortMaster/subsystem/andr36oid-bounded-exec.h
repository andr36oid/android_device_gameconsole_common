#ifndef ANDR36OID_BOUNDED_EXEC_H
#define ANDR36OID_BOUNDED_EXEC_H
/* Do not wait for a killed child stuck in kernel I/O: init must resume. */
static long long a36_exec_clock(void) {
    struct timespec t; clock_gettime(CLOCK_MONOTONIC,&t);
    return (long long)t.tv_sec*1000+t.tv_nsec/1000000;
}
static void a36_exec_failed(int admission,const char *cause) {
    if(!admission){
        char checked[92];a36_property_get("sys.andr36oid.subsystem.direct_checked",checked);
        if(strcmp(checked,"1"))a36_property_set("sys.andr36oid.subsystem.direct_exec_failed","1");
        return;
    }
    char checked[92],direct[92],allowed[92];
    if(!a36_property_get("sys.andr36oid.subsystem.direct_checked",checked)&&
       !a36_property_get("sys.andr36oid.subsystem.direct",direct)&&
       !a36_property_get("sys.andr36oid.framework.allowed",allowed)&&
       !strcmp(checked,"1")&&!strcmp(direct,"0")&&!strcmp(allowed,"1")) {
        /* A late watcher may lose the result lock after the session already
         * published its precise failure and opened Android. Keep that cause,
         * record and counters; this is not a second admission failure. */
        a36_property_set("sys.andr36oid.subsystem.boot_cover","0");
        a36_property_set("sys.andr36oid.graphics.start","1");
        fprintf(stderr,"bounded direct helper ended after Android was released; keeping its recorded outcome\n");
        return;
    }
    a36_property_set("sys.andr36oid.subsystem.direct_exec_failed","1");
    a36_property_set("sys.andr36oid.subsystem.boot_cover","0");
    a36_property_set("sys.andr36oid.subsystem.direct","0");
    a36_property_set("sys.andr36oid.framework.allowed","1");
    a36_property_set("sys.andr36oid.graphics.start","1");
    a36_property_set("persist.andr36oid.subsystem.autostart_error","failed_launch");
    a36_property_set("persist.andr36oid.subsystem.autostart_detail",cause);
    a36_property_set("sys.andr36oid.subsystem.dirty","1");
    a36_property_set("persist.andr36oid.subsystem.dirty","1");
    a36_property_set("sys.andr36oid.subsystem.direct_failure",cause);
    a36_property_set("sys.andr36oid.subsystem.boot_reason","failed_launch");
    a36_property_set("sys.andr36oid.subsystem.boot_outcome","failed");
    a36_property_set("sys.andr36oid.subsystem.boot_android","0");
    a36_property_set("sys.andr36oid.subsystem.boot_pending","0");
    char boot[64];int fd=open("/proc/sys/kernel/random/boot_id",O_RDONLY|O_CLOEXEC);
    if(fd>=0){ssize_t n=read(fd,boot,sizeof(boot)-1);close(fd);if(n>0){while(n&&boot[n-1]=='\n')n--;boot[n]=0;a36_property_set("sys.andr36oid.subsystem.boot_outcome_token",boot);}}
}
static int a36_bounded_exec(int argc,char **argv) {
    if(argc<3)return 2;
    char *end;long seconds=strtol(argv[0],&end,10);
    if(*end||seconds<1||seconds>600)return 2;
    int admission=!strcmp(argv[1],"--admission");
    bool isolated=!strcmp(argv[1],"--isolated");
    if(!admission&&!isolated&&strcmp(argv[1],"--"))return 2;
    if(isolated) {
        struct sigaction action={.sa_handler=stop};
        sigemptyset(&action.sa_mask);
        if(sigaction(SIGTERM,&action,NULL))return 125;
    }
    pid_t child=fork();
    if(child<0){
        if(!isolated)a36_exec_failed(admission,"direct_preparation_failed");
        return 125;
    }
    if(!child){setpgid(0,0);execvp(argv[2],argv+2);_exit(127);}
    setpgid(child,child);
    long long deadline=a36_exec_clock()+seconds*1000;
    int status=0,rc;
    for(;;){
        pid_t p=waitpid(child,&status,WNOHANG);
        if(p==child){rc=WIFEXITED(status)?WEXITSTATUS(status):128+WTERMSIG(status);break;}
        if(p<0&&errno!=EINTR){rc=125;break;}
        if(stopping){rc=128+SIGTERM;break;}
        if(a36_exec_clock()>=deadline){rc=124;break;}
        struct timespec pause={0,20000000};nanosleep(&pause,NULL);
    }
    if(rc){
        kill(-child,SIGKILL);
        if(rc==124||rc==128+SIGTERM)kill(child,SIGKILL);
        if(!isolated&&(admission||rc==124))
            a36_exec_failed(admission,rc==124?"direct_admission_timeout":"direct_preparation_failed");
    }
    return rc;
}
#endif
