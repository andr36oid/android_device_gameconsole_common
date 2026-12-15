/* Private system-content validation, allocation estimates and file inventory. */
static uint64_t content_bytes, content_entries, content_allocated, content_cluster;
static size_t content_root_length;
static int content_emit_tar;
static int content_readonly_index;
static uint64_t content_octal(const unsigned char *p,size_t length) {
    uint64_t value=0;
    if(p[0]&128) {
        require(!(p[0]&64),"negative tar size");value=p[0]&63;
        for(size_t i=1;i<length;i++){require(value<=UINT64_MAX/256,"tar size overflow");value=value*256+p[i];}
        return value;
    }
    size_t i=0;while(i<length && (p[i]==' ' || !p[i]))i++;
    for(;i<length && p[i]>='0' && p[i]<='7';i++){require(value<=UINT64_MAX/8,"tar size overflow");value=value*8+p[i]-'0';}
    for(;i<length;i++)require(!p[i] || p[i]==' ',"tar octal field");
    return value;
}
static void content_name(const char *input,int archive) {
    const char *p=input;
    while(!strncmp(p,"./",2))p+=2;
    require(*p && *p!='/' && strlen(p)<PATH_MAX,"content path");
    if(archive)require(!strcmp(p,"roms") || !strncmp(p,"roms/",5),"tar root must be roms");
    const char *part=p;
    for(;;p++) {
        unsigned char c=(unsigned char)*p;
        require(!c || (c>=32 && c!=127),"content control character");
        if(!c || c=='/') {
            size_t n=(size_t)(p-part);
            require(n && !(n==1 && part[0]=='.') && !(n==2 && part[0]=='.' && part[1]=='.'),"content path component");
            if(!c || !p[1])break;
            part=p+1;
        }
    }
}
static void content_bill(uint64_t size) {
    content_bytes=add(content_bytes,size);content_entries=add(content_entries,1);
    content_allocated=add(content_allocated,add(round_up(size,content_cluster),8192));
}
static void content_pax(const char *data,size_t length,char path[PATH_MAX],uint64_t *size,int global) {
    size_t at=0;
    while(at<length) {
        size_t start=at;uint64_t n=0;
        while(at<length && data[at]>='0' && data[at]<='9'){require(n<=65536,"PAX length");n=n*10+(unsigned)(data[at++]-'0');}
        require(at<length && data[at++]==' ' && n && n<=length-start && data[start+n-1]=='\n',"PAX record");
        size_t end=start+(size_t)n-1;const char *eq=memchr(data+at,'=',end-at);require(eq!=NULL,"PAX key");
        size_t key=(size_t)(eq-(data+at)),value=end-(size_t)(eq-data)-1;
        if(key==4 && !memcmp(data+at,"path",4)) {
            require(!global && value && value<PATH_MAX && !memchr(eq+1,0,value),"PAX path");
            memcpy(path,eq+1,value);path[value]=0;
        } else if(key==4 && !memcmp(data+at,"size",4)) {
            require(!global && value && value<32,"PAX size");char text[32];memcpy(text,eq+1,value);text[value]=0;*size=number(text);
        } else require(key<10 || memcmp(data+at,"GNU.sparse",10),"sparse content tar");
        at=start+(size_t)n;
    }
}
static void content_tar(const char *path) {
    struct stat st;int fd=regular(path,&st);uint64_t offset=0,pax_size=UINT64_MAX;unsigned zero=0;
    char pending[PATH_MAX]={0};unsigned char header[512];
    require(st.st_size>=1024 && !(st.st_size%512),"content tar size");
    while(offset<(uint64_t)st.st_size) {
        readat(fd,header,sizeof(header),offset);offset+=sizeof(header);
        unsigned sum=0;for(unsigned i=0;i<512;i++)sum+=header[i];
        if(!sum){zero++;continue;}
        require(!zero,"tar data after end marker");
        sum=0;for(unsigned i=0;i<512;i++)sum+=(i>=148 && i<156)?32:header[i];
        require(content_octal(header+148,8)==sum,"content tar checksum");
        uint64_t size=content_octal(header+124,12);char type=(char)header[156];
        if(type=='L' || type=='x' || type=='g') {
            require(size && size<=65536 && size<=(uint64_t)st.st_size-offset,"tar extension size");
            char *data=calloc(1,(size_t)size+1);if(!data)die("tar extension allocation");readat(fd,data,(size_t)size,offset);
            if(type=='L'){size_t n=strnlen(data,(size_t)size);require(n && n<PATH_MAX,"GNU tar path");memcpy(pending,data,n);pending[n]=0;}
            else content_pax(data,(size_t)size,pending,&pax_size,type=='g');
            free(data);offset=add(offset,round_up(size,512));require(offset<=(uint64_t)st.st_size,"tar extension bounds");continue;
        }
        require(type==0 || type=='0' || type=='5',"content tar requires regular files and directories");
        char name[PATH_MAX]={0};
        if(*pending){strcpy(name,pending);pending[0]=0;}
        else {
            size_t n=strnlen((char *)header,100),prefix=0;
            if(!memcmp(header+257,"ustar\0",6))prefix=strnlen((char *)header+345,155);
            require(n && n+prefix+2<sizeof(name),"tar path length");
            if(prefix){memcpy(name,header+345,prefix);name[prefix++]='/';}
            memcpy(name+prefix,header,n);name[prefix+n]=0;
        }
        content_name(name,1);
        if(pax_size!=UINT64_MAX){size=pax_size;pax_size=UINT64_MAX;}
        require(type!='5' || !size,"tar directory size");
        require(size<=(uint64_t)st.st_size-offset,"content tar truncated file");
        if(content_emit_tar && type!='5') {
            const char *relative=name;while(!strncmp(relative,"./",2))relative+=2;
            require(!strncmp(relative,"roms/",5) && relative[5],"content file root");relative+=5;
            size_t length=strlen(relative);char encoded[PATH_MAX*2+1],hash[65];tohex((const unsigned char *)relative,length,encoded);
            struct sha256_state state;sha_init(&state);unsigned char data[131072];uint64_t at=0;
            while(at<size){size_t count=size-at>sizeof(data)?sizeof(data):(size_t)(size-at);readat(fd,data,count,offset+at);sha_update(&state,data,count);at+=count;}
            sha_finish(&state,hash);printf("f\t%s\t%" PRIu64 "\t%s\n",encoded,size,hash);
        }
        content_bill(size);offset=add(offset,round_up(size,512));require(offset<=(uint64_t)st.st_size,"tar data bounds");
    }
    require(zero>=2 && !*pending && pax_size==UINT64_MAX,"content tar end marker");close(fd);
}
static int content_tree_estimate(const char *path,const struct stat *st,int type,struct FTW *ftw) {
    (void)ftw;require(type!=FTW_NS && type!=FTW_DNR,"unreadable system content");
    require(S_ISREG(st->st_mode)||S_ISDIR(st->st_mode)||S_ISLNK(st->st_mode),"unsupported system content entry");
    if(strlen(path)>content_root_length)content_name(path+content_root_length+1,0);
    require(st->st_size>=0,"content file size");content_bill(S_ISDIR(st->st_mode)?0:(uint64_t)st->st_size);return 0;
}
static void content_linux_state(const char *path) {
    struct statfs fs;if(statfs(path,&fs))die("content filesystem");
    unsigned long type=(unsigned long)fs.f_type;
    require(type==0xef53 || type==0xf2f52010UL || type==0x9123683eUL || type==0x58465342 || type==0x2fc12fc1,"private content needs a persistent Linux filesystem");
}
static int content_index(const char *path,const struct stat *st,int type,struct FTW *ftw) {
    (void)ftw;require(type!=FTW_NS && type!=FTW_DNR,"unreadable private content");
    if(strlen(path)<=content_root_length)return 0;
    const char *relative=path+content_root_length+1;content_name(relative,0);
    size_t n=strlen(relative);char *encoded=malloc(n*2+1);if(!encoded)die("content index allocation");tohex((const unsigned char *)relative,n,encoded);
    char hash[65]="-",kind;
    if(S_ISREG(st->st_mode)) {
        kind='f';struct stat now;int fd=regular(path,&now);struct sha256_state state;sha_init(&state);
        unsigned char data[131072];uint64_t total=0;
        for(;;){ssize_t got=read(fd,data,sizeof(data));if(got<0 && errno==EINTR)continue;if(got<0)die("content hash");if(!got)break;sha_update(&state,data,(size_t)got);total=add(total,(uint64_t)got);}
        require(total==(uint64_t)now.st_size && now.st_ino==st->st_ino && now.st_dev==st->st_dev,"content changed during inventory");sha_finish(&state,hash);
        if(!content_readonly_index && fsync(fd))die("private content file fsync");
        close(fd);
    } else if(S_ISLNK(st->st_mode)) {
        kind='l';char link[PATH_MAX];ssize_t got=readlink(path,link,sizeof(link));require(got>0 && got<(ssize_t)sizeof(link),"content link");sha(link,(size_t)got,hash);
    } else {
        require(S_ISDIR(st->st_mode),"content inventory entry");kind='d';
        int fd=open(path,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        if(fd<0 || (!content_readonly_index && fsync(fd)))die("private content directory fsync");
        close(fd);
    }
    printf("%c\t%s\t%" PRIu64 "\t%s\n",kind,encoded,(uint64_t)st->st_size,hash);free(encoded);return 0;
}
static int content_command(int argc,char **argv) {
    if(!strcmp(argv[1],"content-tar-index") && argc==3) {
        content_emit_tar=1;content_cluster=4096;content_tar(argv[2]);return 1;
    }
    if(!strcmp(argv[1],"content-publish") && argc==6) {
        char *source=strdup(argv[2]),*target=strdup(argv[3]);if(!source || !target)die("content publication allocation");
        char *a=strrchr(source,'/'),*b=strrchr(target,'/');require(a && b,"content publication paths");*a=0;*b=0;
        require(!strcmp(source,target),"content publication directory");content_linux_state(source);
        int directory=open(source,O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);if(directory<0)die("content publication directory");
        struct stat st;if(fstatat(directory,a+1,&st,AT_SYMLINK_NOFOLLOW))die("content publication source");
        require(S_ISDIR(st.st_mode) && (uint64_t)st.st_dev==number(argv[4]) && (uint64_t)st.st_ino==number(argv[5]),"content publication identity");
        if(fsync(directory) || syscall(SYS_renameat2,directory,a+1,directory,b+1,1) || fsync(directory))die("content publication");
        close(directory);free(source);free(target);return 1;
    }
    if(!strcmp(argv[1],"content-estimate") && argc==5) {
        content_linux_state(argv[4]);(void)space(argv[4],1);content_cluster=cluster<4096?4096:cluster;
        content_tar(argv[2]);
        /* Overlayfs can report lower-file st_dev differently from its directory.
         * Match cp -a: visit physical entries across those device numbers, while
         * still refusing to follow symlinks. FTW_MOUNT would omit native themes. */
        if(strcmp(argv[3],"-")){content_root_length=strlen(argv[3]);if(nftw(argv[3],content_tree_estimate,32,FTW_PHYS))die("theme content walk");}
        uint64_t reserve=add(content_allocated,9)/10,required=add(add(content_allocated,reserve),67108864);
        printf("payload_bytes=%" PRIu64 "\nentries=%" PRIu64 "\nrequired=%" PRIu64 "\n",content_bytes,content_entries,required);return 1;
    }
    if(!strcmp(argv[1],"content-filesystem") && argc==3) { content_linux_state(argv[2]);return 1; }
    if(!strcmp(argv[1],"content-source-index") && argc==3) {
        content_readonly_index=1;content_root_length=strlen(argv[2]);
        if(nftw(argv[2],content_index,32,FTW_PHYS|FTW_MOUNT))die("source content inventory");
        return 1;
    }
    if(!strcmp(argv[1],"content-index") && argc==3) {
        content_linux_state(argv[2]);
        content_root_length=strlen(argv[2]);if(nftw(argv[2],content_index,32,FTW_PHYS|FTW_MOUNT))die("private content inventory");
        int fd=open(argv[2],O_RDONLY|O_DIRECTORY|O_NOFOLLOW|O_CLOEXEC);
        if(fd<0 || fsync(fd))die("private content root fsync");
        close(fd);return 1;
    }
    return 0;
}
