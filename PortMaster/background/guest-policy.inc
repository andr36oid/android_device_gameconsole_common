static void guest_file(const char *root,const char *rel,const char *data,mode_t mode) {
    char p[PATH_MAX]; snprintf(p,sizeof p,"%s%s",root,rel);
    struct stat st; if(!lstat(p,&st) && S_ISLNK(st.st_mode)) { if(unlink(p)) fail("replace guest symlink"); }
    int fd=open(p,O_CREAT|O_TRUNC|O_WRONLY|O_NOFOLLOW|O_CLOEXEC,mode);
    if(fd<0 || write(fd,data,strlen(data))!=(ssize_t)strlen(data) || fchmod(fd,mode)) fail("write guest policy %s",rel);
    close(fd);
}
static void guest_policy(const char *root,const char *kind,const char *net) {
    if(!strcmp(kind,"systemd")) {
        char p[PATH_MAX]; snprintf(p,sizeof p,"%s/etc/machine-id",root);
        struct stat st; bool valid=false;
        if(!lstat(p,&st) && S_ISREG(st.st_mode)) {
            int fd=open(p,O_RDONLY|O_NOFOLLOW|O_CLOEXEC); char stored[64];
            ssize_t n=fd<0?-1:read(fd,stored,sizeof stored); if(fd>=0) close(fd);
            valid=(n==32 || (n==33 && stored[32]=='\n'));
            for(int i=0;valid && i<32;i++) if(!((stored[i]>='0'&&stored[i]<='9') || (stored[i]>='a'&&stored[i]<='f'))) valid=false;
        }
        if(!valid) {
            unsigned char bytes[16]; int random=open("/dev/urandom",O_RDONLY|O_CLOEXEC);
            if(random<0 || read(random,bytes,sizeof bytes)!=(ssize_t)sizeof bytes) fail("machine id entropy"); close(random);
            char id[34]; for(int n=0;n<16;n++) snprintf(id+2*n,3,"%02x",bytes[n]); id[32]='\n'; id[33]=0;
            guest_file(root,"/etc/machine-id",id,0444);
        }
    }
    if(!strcmp(kind,"procd")) {
        guest_file(root,"/etc/inittab",
            "::sysinit:/etc/init.d/rcS S boot\n::shutdown:/etc/init.d/rcS K shutdown\n",0644);
        /* procd's runrc ignores argv[0] and scans /etc/rc.d itself.
         * Remove excluded S/K links in this container's overlay, never lower. */
        safe_target(root,"etc/rc.d");
        char dirpath[PATH_MAX]; snprintf(dirpath,sizeof dirpath,"%s/etc/rc.d",root);
        DIR *dir=opendir(dirpath); if(!dir) fail("open procd service links");
        static const char *disabled[]={"boot","umount","network","firewall","dnsmasq","odhcpd","wpad","sysntpd","sysfixtime","urngd","gpio_switch","led","usb-gadget","bluetoothd","handheld-controls","emulationstation","easyroms","fstab","done","system","sysctl","packet_steering","urandom_seed"};
        struct dirent *de;
        while((de=readdir(dir))) {
            const char *name=de->d_name;
            if((name[0]!='S' && name[0]!='K') || strlen(name)<4) continue;
            for(unsigned n=0;n<sizeof disabled/sizeof *disabled;n++) {
                if(!strcmp(name+3,disabled[n])) {
                    if(unlinkat(dirfd(dir),name,0)) fail("mask hardware/network service"); break;
                }
            }
        }
        closedir(dir);
        (void)net;
    }
}
