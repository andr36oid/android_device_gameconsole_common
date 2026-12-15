/* Streaming ustar/PAX reader. Every parent is opened with O_NOFOLLOW.
 * Imported device nodes, FIFOs and sockets are skipped; /dev is always private. */
static int read_exact(void *buf,size_t n) {
    char *p=buf; size_t done=0;
    while(done<n) { ssize_t r=read(0,p+done,n-done); if(r<0 && errno==EINTR) continue; if(r<=0) return -1; done+=(size_t)r; }
    return 0;
}
static int parent_at(int root,const char *name,char *leaf) {
    char path[PATH_MAX]; if(strlen(name)>=sizeof path || name[0]=='/') die("unsafe tar path");
    strcpy(path,name); int fd=dup(root); if(fd<0) die("dup extraction root");
    char *save=NULL,*part=strtok_r(path,"/",&save); leaf[0]=0;
    while(part) {
        char *next=strtok_r(NULL,"/",&save);
        if(!strcmp(part,"..")) die("tar path escapes root");
        if(!strcmp(part,".")) { part=next; continue; }
        if(strlen(part)>NAME_MAX) die("tar component too long");
        if(!next) { strcpy(leaf,part); return fd; }
        if(mkdirat(fd,part,0755) && errno!=EEXIST) die("tar parent mkdir");
        int sub=openat(fd,part,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        if(sub<0) die("tar parent is not a safe directory"); close(fd); fd=sub; part=next;
    }
    return fd;
}
static unsigned long long tar_num(const unsigned char *p,size_t n) {
    if(p[0]&128) die("base-256 tar metadata unsupported");
    unsigned long long v=0; for(size_t i=0;i<n && p[i];i++) {
        if(p[i]==' ') continue; if(p[i]<'0'||p[i]>'7') die("invalid tar number");
        if(v>(1ULL<<55)) die("tar number too large"); v=v*8+p[i]-'0';
    } return v;
}
static void pax_fields(char *data,size_t size,char *path,char *link) {
    size_t at=0;
    while(at<size) {
        char *end; unsigned long len=strtoul(data+at,&end,10);
        if(!len || len>size-at || *end!=' ' || end>=data+at+len) die("invalid PAX record");
        char *record=end+1; size_t avail=(size_t)(data+at+len-record);
        if(!avail || record[avail-1]!='\n') die("invalid PAX record ending");
        record[avail-1]=0;
        char *eq=strchr(record,'='); if(!eq) die("invalid PAX key"); *eq++=0;
        if(!strcmp(record,"path")||!strcmp(record,"linkpath")) {
            if(strlen(eq)>=PATH_MAX) die("PAX path too long");
            strcpy(!strcmp(record,"path")?path:link,eq);
        } else if(!strcmp(record,"size") || strstr(record,"sparse")) die("PAX size/sparse override unsupported");
        at+=len;
    }
}
static int extract_tar(int argc,char **argv) {
    if(argc!=3) return 2;
    int root=open(argv[2],O_DIRECTORY|O_RDONLY|O_NOFOLLOW|O_CLOEXEC); if(root<0) die("extract root");
    unsigned char h[512],block[512]; unsigned long long total=0; unsigned entries=0;
    char pending_path[PATH_MAX]="", pending_link[PATH_MAX]="";
    for(;;) {
        if(read_exact(h,512)) die("truncated tar header");
        bool zero=true; for(int i=0;i<512;i++) if(h[i]) zero=false;
        if(zero) { if(read_exact(h,512)) die("missing second tar terminator");
            for(int i=0;i<512;i++) if(h[i]) die("invalid tar terminator");
            /* Drain decompressor so it can finish and close cleanly. */
            while(read(0,block,sizeof block)>0) {} close(root); return 0; }
        unsigned sum=0; for(int i=0;i<512;i++) sum+=(i>=148 && i<156)?32:h[i];
        if(sum!=tar_num(h+148,8)) die("tar checksum");
        unsigned long long size=tar_num(h+124,12); if(size>64ULL*1024*1024*1024 || total+size>64ULL*1024*1024*1024 || ++entries>250000) die("tar exceeds import limit"); total+=size;
        char name[PATH_MAX],link[PATH_MAX]; char base[101],prefix[156];
        memcpy(base,h,100); base[100]=0; memcpy(prefix,h+345,155); prefix[155]=0;
        if(pending_path[0]) strcpy(name,pending_path);
        else snprintf(name,sizeof name,"%s%s%s",prefix,prefix[0]?"/":"",base);
        memcpy(link,h+157,100); link[100]=0; if(pending_link[0]) strcpy(link,pending_link);
        char type=(char)h[156];
        if(type=='x' || type=='g' || type=='L' || type=='K') {
            if(size>65536) die("tar metadata too large");
            char *data=calloc(1,(size_t)size+1); if(!data) die("tar metadata allocation");
            for(unsigned long long at=0;at<size;at+=512) {
                if(read_exact(block,512)) die("truncated tar metadata");
                size_t n=(size-at)<512?(size_t)(size-at):512; memcpy(data+at,block,n);
            }
            if(type=='x'||type=='g') pax_fields(data,(size_t)size,pending_path,pending_link);
            else { if(size>=PATH_MAX) die("GNU long path too long"); strcpy(type=='L'?pending_path:pending_link,data); }
            free(data); continue;
        }
        pending_path[0]=pending_link[0]=0;
        struct statvfs space;
        if(fstatvfs(root,&space))die("root import free space");
        unsigned long long unit=space.f_frsize?space.f_frsize:space.f_bsize;
        if(!unit || space.f_bavail>ULLONG_MAX/unit || space.f_bavail*unit<size+67108864ULL+16384ULL){
            errno=0;die("not enough space for private root; keeping64MiB free");
        }
        char leaf[NAME_MAX+1]; int dir=parent_at(root,name,leaf),fd=-1;
        mode_t mode=(mode_t)tar_num(h+100,8)&07777;
        uid_t uid=(uid_t)tar_num(h+108,8); gid_t gid=(gid_t)tar_num(h+116,8);
        if(!leaf[0] && type!='5') die("empty tar member");
        if(type=='5' && !leaf[0]) {
            if(fchown(root,uid,gid)||fchmod(root,mode)) die("tar root permissions");
        } else if(type=='5' && leaf[0]) {
            if(mkdirat(dir,leaf,mode|0700) && errno!=EEXIST) die("tar directory");
            fd=openat(dir,leaf,O_DIRECTORY|O_RDONLY|O_NOFOLLOW|O_CLOEXEC); if(fd<0) die("tar directory replaced");
            if(fchown(fd,uid,gid)||fchmod(fd,mode)) die("tar directory permissions"); close(fd); fd=-1;
        } else if(type=='0'||type==0) {
            fd=openat(dir,leaf,O_WRONLY|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0600); if(fd<0) die("duplicate or unsafe tar file");
            if(fchown(fd,uid,gid)||fchmod(fd,mode)) die("tar file permissions");
        } else if(type=='2') {
            if(symlinkat(link,dir,leaf) || fchownat(dir,leaf,uid,gid,AT_SYMLINK_NOFOLLOW)) die("tar symlink");
        } else if(type=='1') {
            char target[NAME_MAX+1]; int src=parent_at(root,link,target); struct stat st;
            if(!target[0] || fstatat(src,target,&st,AT_SYMLINK_NOFOLLOW) || !S_ISREG(st.st_mode)) die("unsafe tar hardlink");
            if(linkat(src,target,dir,leaf,0)) die("tar hardlink"); close(src);
        } else if(type!='5' && type!='3' && type!='4' && type!='6') die("unsupported tar member");
        for(unsigned long long at=0;at<size;at+=512) {
            if(read_exact(block,512)) die("truncated tar data");
            size_t n=(size-at)<512?(size_t)(size-at):512;
            if(fd>=0 && write(fd,block,n)!=(ssize_t)n) die("tar write");
        }
        if(fd>=0) { if(fchmod(fd,mode))die("tar final file permissions"); close(fd); } close(dir);
    }
}
