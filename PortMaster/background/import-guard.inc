/* A root import owns storage only until its internal snapshot is complete.
 * Card release changes an epoch, then waits for this import-only lock. */
static volatile sig_atomic_t import_stop;
static void import_signal(int signal_number) { (void)signal_number; import_stop=1; }
static bool import_epoch_same(const char *path,const struct stat *before,bool existed) {
    struct stat current;
    if(lstat(path,&current))return !existed && errno==ENOENT;
    return existed && S_ISREG(current.st_mode) &&
        current.st_dev==before->st_dev && current.st_ino==before->st_ino;
}
static int import_lock(const char *path,const char *epoch,const struct stat *before,bool existed) {
    int fd=open(path,O_CREAT|O_RDWR|O_CLOEXEC|O_NOFOLLOW,0600);
    if(fd<0)die("root import lock");
    for(;;) {
        if(import_stop || !import_epoch_same(epoch,before,existed)){close(fd);return -1;}
        if(!flock(fd,LOCK_EX|LOCK_NB))return fd;
        if(errno!=EWOULDBLOCK && errno!=EINTR)die("root import lock");
        usleep(100000);
    }
}
static int importing(int argc,char **argv) {
    /* importing IMPORT_LOCK STORAGE_LOCK MANAGEMENT_LOCK EPOCH STAGE -- COMMAND... */
    if(argc<9 || strcmp(argv[7],"--"))return 2;
    struct stat epoch;
    bool existed=!lstat(argv[5],&epoch);
    if((existed && !S_ISREG(epoch.st_mode)) || (!existed && errno!=ENOENT))die("root import epoch");
    import_stop=0;
    struct sigaction action={.sa_handler=import_signal};sigemptyset(&action.sa_mask);
    sigaction(SIGTERM,&action,NULL);sigaction(SIGINT,&action,NULL);sigaction(SIGHUP,&action,NULL);
    int locks[3];
    for(int n=0;n<3;n++) {
        locks[n]=import_lock(argv[n+2],argv[5],&epoch,existed);
        if(locks[n]<0) {
            for(int k=0;k<n;k++)close(locks[k]);
            fprintf(stderr,"root import canceled: storage is being released\n");return 125;
        }
    }
    if(prctl(PR_SET_CHILD_SUBREAPER,1,0,0,0))die("root import subreaper");
    pid_t child=fork();if(child<0)die("fork root import");
    if(!child) {
        if(setsid()<0)_exit(125);
        if(prctl(PR_SET_PDEATHSIG,SIGKILL) || getppid()==1)_exit(125);
        signal(SIGTERM,SIG_DFL);signal(SIGINT,SIG_DFL);signal(SIGHUP,SIG_DFL);
        for(int n=0;n<3;n++)close(locks[n]);
        execvp(argv[8],argv+8);_exit(127);
    }
    int status=0;bool canceled=false;long long deadline=0;
    for(;;) {
        siginfo_t result={0};
        int waited=waitid(P_PID,child,&result,WEXITED|WNOHANG|WNOWAIT);
        if(!waited && result.si_pid==child)break;
        if(waited<0 && errno!=EINTR)die("wait root import");
        if(!canceled && (import_stop || !import_epoch_same(argv[5],&epoch,existed))) {
            canceled=true;deadline=now_ms()+3000;
            if(kill(-child,SIGTERM) && errno==ESRCH)kill(child,SIGTERM);
        }
        if(canceled && now_ms()>=deadline){if(kill(-child,SIGKILL) && errno==ESRCH)kill(child,SIGKILL);}
        usleep(100000);
    }
    /* No copy/decompressor can retain card descriptors after cancellation.
     * The shell's TERM cleanup is allowed three seconds before escalation. */
    if(canceled) {
        // Keep the leader unreaped until after its group is signaled, so its
        // pid cannot be recycled into an unrelated process group.
        kill(-child,SIGKILL);
    }
    while(waitpid(child,&status,0)<0){if(errno!=EINTR)die("reap root import");}
    if(canceled) {
        while(waitpid(-1,NULL,0)>0 || errno==EINTR){}
        fprintf(stderr,"root import canceled: storage is being released\n");
    }
    if(canceled || !WIFEXITED(status) || WEXITSTATUS(status)) {
        // mksh may leave its EXIT trap unrun when a foreground pipe is
        // terminated. Clean its unpublished stage outside the canceled group,
        // while the import and management locks still exclude a replacement.
        pid_t cleanup=fork();if(cleanup<0)die("fork import cleanup");
        if(!cleanup){execlp("rm","rm","-rf","--",argv[6],NULL);_exit(127);}
        int cleaned;while(waitpid(cleanup,&cleaned,0)<0){if(errno!=EINTR)die("wait import cleanup");}
        if(!WIFEXITED(cleaned) || WEXITSTATUS(cleaned))fprintf(stderr,"root import stage needs cleanup\n");
    }
    for(int n=0;n<3;n++)close(locks[n]);
    return canceled?125:WIFEXITED(status)?WEXITSTATUS(status):128+WTERMSIG(status);
}
