#ifndef ANDR36OID_LEAVE_MENU_H
#define ANDR36OID_LEAVE_MENU_H
#include <strings.h>
#include "andr36oid-leave-strings.h"

struct leave_choice {long long automatic,hard;bool countdown;unsigned selected;};
static void leave_choice_begin(struct leave_choice *s,long long now) {
    *s=(struct leave_choice){now+5000,now+30000,true,0};
}
/* 0 waiting, 1 Android, 2 explicitly confirmed power off. */
static int leave_choice_update(struct leave_choice *s,long long now,int dpad,bool confirm) {
    if(now>=s->hard)return 1;
    if(dpad){s->countdown=false;if(dpad==-1||dpad==1)s->selected^=1;}
    if(confirm)return s->selected?2:1;
    return s->countdown&&now>=s->automatic?1:0;
}
static const struct leave_strings *leave_locale(const char *locale) {
    const struct leave_strings *fallback=&leave_translations[0];
    if(!locale)return fallback;
    char name[64];snprintf(name,sizeof name,"%s",locale);
    for(char *p=name;*p;p++)if(*p=='_')*p='-';
    for(unsigned pass=0;pass<2;pass++){
        for(size_t i=0;i<sizeof leave_translations/sizeof leave_translations[0];i++)
            if(!strcasecmp(name,leave_translations[i].locale))return &leave_translations[i];
        char *dash=strchr(name,'-');if(!dash)break;*dash=0;
    }
    return fallback;
}
static bool leave_font_covers(FT_Face face,const char *text) {
    while(*text)if(!FT_Get_Char_Index(face,loading_utf8(&text)))return false;
    return true;
}
static int leave_open_font(FT_Library library,const struct leave_strings *text,
                           const char *name,const char *locale,FT_Face *face) {
    const char *font=getenv("A36_LOADING_FONT");
    if(!font||!*font)font="/system/fonts/Roboto-Medium.ttf";
    if(FT_New_Face(library,font,0,face))return 1;
    if(leave_font_covers(*face,name)&&leave_font_covers(*face,text->title)&&
       leave_font_covers(*face,text->android)&&leave_font_covers(*face,text->power)&&
       leave_font_covers(*face,text->countdown)&&leave_font_covers(*face,text->controls))return 0;
    /* The shipped collection contains JP, KR, SC, TC and HK faces, each
     * including Latin and CJK. Keep the appropriate regional Han glyphs. */
    long index=0;
    if(locale&&(!strncasecmp(locale,"ko",2)))index=1;
    else if(locale&&!strncasecmp(locale,"zh",2)){
        index=2;
        if(strstr(locale,"TW")||strstr(locale,"Hant"))index=3;
        else if(strstr(locale,"HK"))index=4;
    }
    font=getenv("A36_LEAVE_CJK_FONT");
    if(!font||!*font)font="/system/fonts/NotoSansCJK-Regular.ttc";
    FT_Done_Face(*face);*face=NULL;
    return FT_New_Face(library,font,index,face)?1:0;
}
static int leave_draw(struct loading_frame *frame,FT_Face face,const struct leave_strings *text,
                      const char *name,const struct leave_choice *state,int seconds) {
    memset(frame->pixels,0,(size_t)frame->width*frame->height*4);
    for(size_t i=0;i<(size_t)frame->width*frame->height;i++)frame->pixels[i*4+3]=255;
    unsigned size=frame->width/25;if(size<16)size=16;if(size>32)size=32;
    char title[640],row[640],countdown[640];
    snprintf(title,sizeof title,text->title,name);
    loading_fitted_text(frame,face,title,size,(int)(frame->height*13/100),255,"leave title",0,0);
    snprintf(row,sizeof row,"%s%s",state->selected==0?"> ":"  ",text->android);
    loading_fitted_text(frame,face,row,size,(int)(frame->height*36/100),state->selected==0?255:179,"leave Android",0,0);
    snprintf(row,sizeof row,"%s%s",state->selected==1?"> ":"  ",text->power);
    loading_fitted_text(frame,face,row,size,(int)(frame->height*53/100),state->selected==1?255:179,"leave power",0,0);
    if(state->countdown){snprintf(countdown,sizeof countdown,text->countdown,seconds);
        loading_fitted_text(frame,face,countdown,size,(int)(frame->height*79/100),179,"leave countdown",0,0);}
    loading_fitted_text(frame,face,text->controls,size,(int)(frame->height*93/100),179,"leave controls",0,0);
    return 0;
}
static int leave_menu(const char *name,const char *rotation_text,const char *locale,const char *brightness) {
    int fb=-1,drm=-1,rc=1,count=0,answer=0;bool master=false;
    struct fb_var_screeninfo v;struct fb_fix_screeninfo f;struct loading_frame frame={0};
    struct pollfd inputs[24];bool native[24];FT_Library library=NULL;FT_Face face=NULL;
    fb=open("/dev/graphics/fb0",O_RDWR|O_CLOEXEC);
    if(fb<0||ioctl(fb,FBIOGET_VSCREENINFO,&v)||ioctl(fb,FBIOGET_FSCREENINFO,&f))goto done;
    char *end;unsigned long rotation=strtoul(rotation_text,&end,10);
    if(!*rotation_text||*end||rotation>270||rotation%90)goto done;
    frame.width=rotation%180?v.yres:v.xres;frame.height=rotation%180?v.xres:v.yres;
    if(frame.width<240||frame.height<240||frame.width>2048||frame.height>2048)goto done;
    frame.pixels=calloc((size_t)frame.width*frame.height,4);if(!frame.pixels)goto done;
    count=boot_menu_input(inputs,native,24);if(count<1)goto done;
    if(FT_Init_FreeType(&library))goto done;
    const struct leave_strings *text=leave_locale(locale);
    if(leave_open_font(library,text,name,locale,&face))goto done;
    drm=open("/dev/dri/card0",O_RDWR|O_CLOEXEC);if(drm<0)goto done;
    struct drm_set_client_cap cap={.capability=DRM_CLIENT_CAP_ATOMIC,.value=1};
    if(ioctl(drm,DRM_IOCTL_SET_CLIENT_CAP,&cap)||ioctl(drm,DRM_IOCTL_SET_MASTER,0))goto done;
    master=true;
    struct leave_choice state;leave_choice_begin(&state,boot_menu_ms());
    int last_seconds=-2;unsigned last_selected=~0U;bool first=true;
    while(!(answer=leave_choice_update(&state,boot_menu_ms(),0,false))){
        long long now=boot_menu_ms();int seconds=state.countdown?(int)((state.automatic-now+999)/1000):-1;
        if(seconds!=last_seconds||state.selected!=last_selected){
            if(leave_draw(&frame,face,text,name,&state,seconds)||splash_render(fb,&frame,&v,&f,(unsigned)rotation))goto done;
            if(first){
                /* Admission proved an already initialized panel. As with the
                 * return picture, use only ordinary kernel fbdev restore,
                 * after the old guest master has gone. Never KD_TEXT. */
                if(ioctl(drm,DRM_IOCTL_DROP_MASTER,0))goto done;master=false;
                v.activate=FB_ACTIVATE_NOW|FB_ACTIVATE_FORCE;
                if(ioctl(fb,FBIOPUT_VSCREENINFO,&v)||ioctl(fb,FBIOBLANK,FB_BLANK_UNBLANK))goto done;
                if(ioctl(fb,FBIOGET_VSCREENINFO,&v)||ioctl(fb,FBIOGET_FSCREENINFO,&f))goto done;
                if(frame.width!=(rotation%180?v.yres:v.xres)||frame.height!=(rotation%180?v.xres:v.yres))goto done;
                if(splash_render(fb,&frame,&v,&f,(unsigned)rotation))goto done;
                struct splash_brightness lights[8];unsigned n=splash_read_brightness(brightness,lights,8);
                for(unsigned i=0;i<n;i++){
                    FILE *out=fopen(lights[i].node,"we");if(!out)continue;
                    fprintf(out,"%u\n",lights[i].value?lights[i].value:1);fclose(out);
                }
                first=false;
            }
            if(splash_scanout_check(drm,fb,&v,&f))goto done;
            last_seconds=seconds;last_selected=state.selected;
        }
        int ready=poll(inputs,(nfds_t)count,100);if(ready<0&&errno!=EINTR)goto done;
        for(int i=0;i<count;i++){
            if(inputs[i].revents&(POLLERR|POLLHUP|POLLNVAL))goto done;
            if(!(inputs[i].revents&POLLIN))continue;
            struct input_event e;ssize_t got;
            while((got=read(inputs[i].fd,&e,sizeof e))==(ssize_t)sizeof e){
                int dpad=0;bool confirm=false;
                if(e.type==EV_KEY&&e.value==1){
                    confirm=e.code==a36_pad_code(A36_PAD_A,native[i])||(!native[i]&&e.code==BTN_SOUTH)||e.code==KEY_ENTER;
                    if(e.code==a36_pad_code(A36_PAD_UP,native[i])||e.code==KEY_UP)dpad=-1;
                    else if(e.code==a36_pad_code(A36_PAD_DOWN,native[i])||e.code==KEY_DOWN)dpad=1;
                    else if(e.code==a36_pad_code(A36_PAD_LEFT,native[i])||e.code==a36_pad_code(A36_PAD_RIGHT,native[i])||e.code==KEY_LEFT||e.code==KEY_RIGHT)dpad=2;
                }else if(e.type==EV_ABS&&e.value){if(e.code==ABS_HAT0Y)dpad=e.value<0?-1:1;else if(e.code==ABS_HAT0X)dpad=2;}
                answer=leave_choice_update(&state,boot_menu_ms(),dpad,confirm);if(answer)goto chosen;
            }
            if(got>=0||(errno!=EAGAIN&&errno!=EWOULDBLOCK))goto done;
        }
    }
chosen:
    puts(answer==2?"shutdown":"android");rc=0;
done:
    if(master)ioctl(drm,DRM_IOCTL_DROP_MASTER,0);
    if(face)FT_Done_Face(face);if(library)FT_Done_FreeType(library);
    for(int i=0;i<count;i++)close(inputs[i].fd);
    if(drm>=0)close(drm);if(fb>=0)close(fb);free(frame.pixels);
    return rc;
}
#endif
