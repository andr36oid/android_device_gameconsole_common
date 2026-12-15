#include <glob.h>
#include "andr36oid-gamepad.h"
struct boot_menu_entry {char id[65],label[257];};
static long long boot_menu_ms(void){struct timespec t;clock_gettime(CLOCK_MONOTONIC,&t);return t.tv_sec*1000LL+t.tv_nsec/1000000;}
static int boot_menu_input(struct pollfd *fds,bool *native,unsigned maximum){
    glob_t nodes={0};unsigned count=0;
    if(glob("/dev/input/event*",0,NULL,&nodes))return 0;
    for(size_t i=0;i<nodes.gl_pathc&&count<maximum;i++){
        int fd=open(nodes.gl_pathv[i],O_RDONLY|O_NONBLOCK|O_CLOEXEC);if(fd<0)continue;
        struct input_id id={0};char name[256]={0},sys[PATH_MAX],resolved[PATH_MAX];
        const char *event=strrchr(nodes.gl_pathv[i],'/');snprintf(sys,sizeof sys,"/sys/class/input/%s",event?event+1:"");
        if(ioctl(fd,EVIOCGID,&id)||id.bustype==BUS_VIRTUAL||id.bustype==BUS_USB||id.bustype==BUS_BLUETOOTH||
           (realpath(sys,resolved)&&strstr(resolved,"/virtual/"))||ioctl(fd,EVIOCGNAME(sizeof name-1),name)<0||
           !((id.vendor==0x484b&&id.product==0x1100)||strstr(name,"GO-Super Gamepad")||strstr(name,"odroidgo")||strstr(name,"gpio"))){close(fd);continue;}
        native[count]=a36_pad_native_fd(fd);fds[count]=(struct pollfd){fd,POLLIN,0};count++;
    }
    globfree(&nodes);return (int)count;
}
static int boot_menu(const char *list,const char *saved,const char *rotation_text){
    struct boot_menu_entry entries[24];unsigned count=0,selected=0;bool saved_found=false;FILE *file=fopen(list,"re");if(!file)return 1;
    char line[400];while(count<24&&fgets(line,sizeof line,file)){
        char *tab=strchr(line,'\t');if(!tab)continue;*tab++=0;tab[strcspn(tab,"\r\n")]=0;
        if(strcmp(line,"android")&&(strlen(line)!=64||strspn(line,"0123456789abcdef")!=64))continue;
        if(!*tab||strlen(tab)>256)continue;
        bool duplicate=false;for(unsigned i=0;i<count;i++)if(!strcmp(entries[i].id,line))duplicate=true;if(duplicate)continue;
        snprintf(entries[count].id,sizeof entries[count].id,"%s",line);snprintf(entries[count].label,sizeof entries[count].label,"%s",tab);
        if(!strcmp(line,saved)){selected=count;saved_found=true;}count++;
    }
    fclose(file);if(!count)return 1;
    // A missing saved identity cannot hide the menu. Keep Android as the safe
    // countdown choice while retaining the saved property for a later start.
    if(!saved_found){selected=0;for(unsigned i=0;i<count;i++)if(!strcmp(entries[i].id,"android")){selected=i;break;}}

    int fd=open("/dev/graphics/fb0",O_RDWR|O_CLOEXEC),drm=-1,result=1;
    struct fb_var_screeninfo v;struct fb_fix_screeninfo f;struct loading_frame frame={0};unsigned char *original=NULL;struct pollfd inputs[24];bool native[24];int input_count=0;bool original_valid=false;
    if(fd<0||ioctl(fd,FBIOGET_VSCREENINFO,&v)||ioctl(fd,FBIOGET_FSCREENINFO,&f))goto done;
    unsigned rotation=v.rotate<4?v.rotate*90:0;if(rotation_text&&*rotation_text){char *end;unsigned long r=strtoul(rotation_text,&end,10);if(*end||r>270||r%90)goto done;rotation=(unsigned)r;}
    frame.width=rotation%180?v.yres:v.xres;frame.height=rotation%180?v.xres:v.yres;
    size_t length=(size_t)f.line_length*v.yres_virtual;
    if(frame.width<320||frame.height<240||frame.width>2048||frame.height>2048||!length||length>32U*1024*1024)goto done;
    original=malloc(length);frame.pixels=calloc((size_t)frame.width*frame.height,4);if(!original||!frame.pixels||pread(fd,original,length,0)!=(ssize_t)length)goto done;
    original_valid=true;
    drm=open("/dev/dri/card0",O_RDWR|O_CLOEXEC);if(drm<0)goto done;
    input_count=boot_menu_input(inputs,native,24);
    FT_Library library;FT_Face face;if(FT_Init_FreeType(&library))goto done;
    const char *font=getenv("A36_LOADING_FONT");if(!font||!*font)font="/system/fonts/Roboto-Medium.ttf";
    if(FT_New_Face(library,font,0,&face)){FT_Done_FreeType(library);goto done;}
    long long begin=boot_menu_ms(),automatic=begin+5000,hard=begin+30000;bool countdown=true,confirmed=false,manual=false;int last_seconds=-1;unsigned last_selected=~0U;
    while(boot_menu_ms()<hard){
        long long now=boot_menu_ms();int seconds=countdown?(int)((automatic-now+999)/1000):-1;
        if(countdown&&now>=automatic){confirmed=true;break;}
        if(seconds!=last_seconds||selected!=last_selected){
            memset(frame.pixels,0,(size_t)frame.width*frame.height*4);
            for(size_t i=0;i<(size_t)frame.width*frame.height;i++)frame.pixels[i*4+3]=255;
            unsigned size=frame.width/26;if(size<16)size=16;if(size>32)size=32;
            loading_fitted_text(&frame,face,"Start",size,(int)(frame.height/10),255,"menu heading",0,0);
            unsigned visible=frame.height/(size+18)-4;if(visible<2)visible=2;if(visible>count)visible=count;
            unsigned first=selected>=visible?selected-visible+1:0;
            for(unsigned i=0;i<visible;i++){unsigned n=first+i;char label[280];snprintf(label,sizeof label,"%s%s",n==selected?"\xe2\x96\xb8 ":"  ",entries[n].label);loading_fitted_text(&frame,face,label,size,(int)(frame.height/5+i*(size+18)),n==selected?255:179,"menu choice",0,0);}
            char hint[350];if(countdown)snprintf(hint,sizeof hint,"Starts %s in %d",entries[selected].label,seconds);else snprintf(hint,sizeof hint,"\xe2\x86\x91\xe2\x86\x93 choose   A start");
            loading_fitted_text(&frame,face,hint,size,(int)(frame.height*92/100),179,"menu hint",0,0);
            if(splash_render(fd,&frame,&v,&f,rotation)||splash_scanout_check(drm,fd,&v,&f))break;
            last_seconds=seconds;last_selected=selected;
        }
        int wait_ms=100;if(poll(inputs,(nfds_t)input_count,wait_ms)<0&&errno!=EINTR)break;
        for(int i=0;i<input_count;i++)if(inputs[i].revents&POLLIN){struct input_event e;while(read(inputs[i].fd,&e,sizeof e)==sizeof e){int direction=0;
            if(e.type==EV_KEY&&e.value==1){if(e.code==a36_pad_code(A36_PAD_A,native[i])||(!native[i]&&e.code==BTN_SOUTH)||e.code==KEY_ENTER){confirmed=true;manual=true;goto finish;}
                if(e.code==a36_pad_code(A36_PAD_UP,native[i])||e.code==KEY_UP)direction=-1;
                if(e.code==a36_pad_code(A36_PAD_DOWN,native[i])||e.code==KEY_DOWN)direction=1;
            }else if(e.type==EV_ABS&&e.code==ABS_HAT0Y&&e.value)direction=e.value<0?-1:1;
            if(direction){countdown=false;selected=(selected+count+(unsigned)(direction<0?count-1:1))%count;}
        }}
    }
finish:
    FT_Done_Face(face);FT_Done_FreeType(library);
    if(confirmed){printf("%s\t%d\n",entries[selected].id,manual?1:0);result=0;}
done:
    // On any failure or hard cap, put the kernel picture back and use the saved choice.
    if(result&&fd>=0&&original_valid){size_t length=(size_t)f.line_length*v.yres_virtual;size_t sent=0;while(sent<length){ssize_t n=pwrite(fd,original+sent,length-sent,(off_t)sent);if(n<=0)break;sent+=(size_t)n;}}
    for(int i=0;i<input_count;i++)close(inputs[i].fd);
    if(drm>=0)close(drm);if(fd>=0)close(fd);free(original);free(frame.pixels);return result;
}
