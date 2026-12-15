#ifndef A36_LOADING_NO_LABEL
#include <ft2build.h>
#include FT_FREETYPE_H
static unsigned loading_utf8(const char **cursor) {
    const unsigned char *p=(const unsigned char *)*cursor;unsigned c=*p++,count=0,min=0;
    if(c<128){*cursor=(const char *)p;return c;}
    if(c>=0xc2&&c<=0xdf){c&=31;count=1;min=128;}
    else if(c>=0xe0&&c<=0xef){c&=15;count=2;min=2048;}
    else if(c>=0xf0&&c<=0xf4){c&=7;count=3;min=65536;}
    else {*cursor=(const char *)p;return 0xfffd;}
    for(unsigned n=0;n<count;n++){if((*p&0xc0)!=0x80){*cursor=(const char *)p;return 0xfffd;}c=(c<<6)|(*p++&63);}
    *cursor=(const char *)p;return c<min||c>0x10ffff||(c>=0xd800&&c<=0xdfff)?0xfffd:c;
}
static int loading_text_width(FT_Face face,const char *text) {
    int width=0;while(*text){unsigned c=loading_utf8(&text);if(!FT_Load_Char(face,c,FT_LOAD_DEFAULT))width+=(int)(face->glyph->advance.x>>6);}return width;
}
static void loading_blend(unsigned char *pixel,unsigned white,unsigned alpha) {
    for(unsigned n=0;n<3;n++)pixel[n]=(unsigned char)((white*alpha+pixel[n]*(255-alpha)+127)/255);
    pixel[3]=255;
}
static void loading_text_draw(struct loading_frame *frame,FT_Face face,const char *text,int pen,int baseline,unsigned opacity,int shadow) {
    while(*text){unsigned c=loading_utf8(&text);if(FT_Load_Char(face,c,FT_LOAD_RENDER))continue;
        FT_GlyphSlot glyph=face->glyph;FT_Bitmap *bitmap=&glyph->bitmap;
        if(bitmap->pixel_mode==FT_PIXEL_MODE_GRAY&&bitmap->pitch>0)
            for(unsigned y=0;y<bitmap->rows;y++)for(unsigned x=0;x<bitmap->width;x++){
                int px=pen+glyph->bitmap_left+(int)x+shadow,py=baseline-glyph->bitmap_top+(int)y+shadow;
                if(px<0||py<0||(unsigned)px>=frame->width||(unsigned)py>=frame->height)continue;
                unsigned alpha=opacity*bitmap->buffer[(size_t)y*bitmap->pitch+x]/255;
                loading_blend(frame->pixels+((size_t)py*frame->width+(unsigned)px)*4,shadow?0:255,alpha);
            }
        pen+=(int)(glyph->advance.x>>6);
    }
}
/* right_edge>0: end the text there, using at most `room` pixels; 0: centre it in 92% of the width. */
static void loading_fitted_text(struct loading_frame *frame,FT_Face face,const char *input,unsigned size,int baseline,unsigned opacity,const char *kind,int right_edge,int room) {
    char text[4096];size_t length=strnlen(input,sizeof(text));if(!length||length>=sizeof(text))return;
    memcpy(text,input,length+1);unsigned minimum=(size*60+99)/100,chosen=size;
    int available=right_edge>0?room:(int)frame->width*92/100-4,width=0;
    if(available<=0)return;
    for(;;){if(FT_Set_Pixel_Sizes(face,0,chosen))return;width=loading_text_width(face,text);if(width<=available||chosen<=minimum)break;chosen--;}
    bool ellipsized=false;
    if(width>available){const char *ellipsis="\xe2\x80\xa6";int extra=loading_text_width(face,ellipsis);
        while(length&&loading_text_width(face,text)+extra>available){do {length--;}while(length&&((unsigned char)text[length]&0xc0)==0x80);text[length]=0;}
        if(length+3>=sizeof(text))return;
        memcpy(text+length,ellipsis,4);width=loading_text_width(face,text);ellipsized=true;
    }
    int x=right_edge>0?right_edge-width:((int)frame->width-width)/2,shadow=2;
    loading_text_draw(frame,face,text,x,baseline,179,shadow);
    loading_text_draw(frame,face,text,x,baseline,opacity,0);
    fprintf(stderr,"loading %s: size=%u minimum=%u width=%d x=%d baseline=%d opacity=%u ellipsis=%d\n",kind,chosen,minimum,width,x,baseline,opacity,ellipsized);
}
static void loading_texts(struct loading_frame *frame,const char *label) {
    if(!frame->pixels||!label||!*label)return;
    FT_Library library;FT_Face face;if(FT_Init_FreeType(&library))return;
    const char *font=getenv("A36_LOADING_FONT");if(!font||!*font)font="/system/fonts/Roboto-Medium.ttf";
    if(FT_New_Face(library,font,0,&face)){FT_Done_FreeType(library);return;}
    /* Every loading sheet carries its own "LOADING" mark at the top left and a
     * title box at the bottom right. The system name goes on the mark's line at
     * the right edge. Android shows networking advice in its own handover UI;
     * the loading and return pictures never draw a hint. */
    unsigned height=frame->height,width=frame->width;
    unsigned size=height/30;if(size<14)size=14;if(size>32)size=32;
    if(label&&*label){int margin=(int)width*36/1000,right=(int)width-margin,room=right-(int)width*24/100;
        if(room>0)loading_fitted_text(frame,face,label,size,(int)(height*51/1000+size*36/100),230,"label",right,room);}
    FT_Done_Face(face);FT_Done_FreeType(library);
}
static __attribute__((unused)) void loading_label(struct loading_frame *frame) {
    loading_texts(frame,getenv("A36_LOADING_LABEL"));
}
#else
static void loading_label(struct loading_frame *frame) {(void)frame;}
#endif
