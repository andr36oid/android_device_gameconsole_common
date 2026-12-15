/* Read kernel atomic state before opening card0: opening the last primary DRM
 * client can itself take/release master and invoke the driver's lastclose. An
 * uninitialised display must never be probed through that path. */
static bool display_state_ready(FILE *file) {
    struct display_plane {char crtc[64];unsigned fb;} planes[64]={0};
    struct display_crtc {char name[64];int enabled,active;} crtcs[64]={0};
    unsigned np=0,nc=0;int plane=-1,crtc=-1;char line[512];size_t bytes=0;
    while(fgets(line,sizeof(line),file)) {
        bytes+=strlen(line);if(bytes>256U*1024U)return false;
        if(!strncmp(line,"plane[",6)) {
            if(np>=64)return false;
            plane=(int)np++;crtc=-1;continue;
        }
        if(!strncmp(line,"crtc[",5)) {
            if(nc>=64)return false;
            crtc=(int)nc++;plane=-1;
            char *colon=strchr(line,':');if(!colon)return false;colon++;
            while(*colon==' '||*colon=='\t')colon++;
            size_t length=strcspn(colon,"\r\n");if(!length||length>=sizeof(crtcs[0].name))return false;
            memcpy(crtcs[crtc].name,colon,length);continue;
        }
        if(!strncmp(line,"connector[",10)){plane=-1;crtc=-1;continue;}
        char *p=line;while(*p==' '||*p=='\t')p++;
        if(plane>=0) {
            if(!strncmp(p,"crtc=",5)){p+=5;size_t length=strcspn(p,"\r\n");if(length>=sizeof(planes[0].crtc))return false;memcpy(planes[plane].crtc,p,length);}
            else if(!strncmp(p,"fb=",3)){unsigned fb;if(sscanf(p+3,"%u",&fb)==1)planes[plane].fb=fb;}
        }else if(crtc>=0) {
            if(!strcmp(p,"enable=1\n")||!strcmp(p,"enable=1\r\n"))crtcs[crtc].enabled=1;
            if(!strcmp(p,"active=1\n")||!strcmp(p,"active=1\r\n"))crtcs[crtc].active=1;
        }
    }
    for(unsigned i=0;i<nc;i++)if(crtcs[i].enabled&&crtcs[i].active)
        for(unsigned j=0;j<np;j++)if(planes[j].fb&&!strcmp(planes[j].crtc,crtcs[i].name))return true;
    return false;
}
static bool display_already_active(void) {
    FILE *file=fopen("/sys/kernel/debug/dri/0/state","re");if(!file)return false;
    bool ready=display_state_ready(file);fclose(file);return ready;
}
