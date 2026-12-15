/* Read-only scanout evidence for direct boot health. Never takes DRM master. */
#include <sys/mman.h>
#include <drm/drm_fourcc.h>
#ifndef DRM_IOCTL_MODE_GETFB2
#define DRM_IOCTL_MODE_GETFB2 DRM_IOWR(0xce, struct drm_mode_fb_cmd2)
#endif
static long long a36_frame_ms(void) {
    struct timespec t; if(clock_gettime(CLOCK_BOOTTIME,&t))return -1;
    return (long long)t.tv_sec*1000+t.tv_nsec/1000000;
}
static void a36_frame_release_handles(int fd,const struct drm_mode_fb_cmd2 *fb){for(unsigned i=0;i<4;i++){if(!fb->handles[i])continue;int duplicate=0;for(unsigned j=0;j<i;j++)if(fb->handles[i]==fb->handles[j])duplicate=1;if(!duplicate){struct drm_gem_close c={.handle=fb->handles[i]};ioctl(fd,DRM_IOCTL_GEM_CLOSE,&c);}}}
static int a36_frame_current(int fd,struct drm_mode_fb_cmd2 *out,uint32_t *crtc_id){
 uint32_t planes[128];struct drm_mode_get_plane_res res={.count_planes=128,.plane_id_ptr=(uintptr_t)planes};uint64_t area=0;
 memset(out,0,sizeof(*out));
 if(ioctl(fd,DRM_IOCTL_MODE_GETPLANERESOURCES,&res)||res.count_planes>128)return 1;
 for(unsigned i=0;i<res.count_planes;i++){
  struct drm_mode_get_plane plane={.plane_id=planes[i]};if(ioctl(fd,DRM_IOCTL_MODE_GETPLANE,&plane)||!plane.crtc_id||!plane.fb_id)continue;
  struct drm_mode_crtc crtc={.crtc_id=plane.crtc_id};if(ioctl(fd,DRM_IOCTL_MODE_GETCRTC,&crtc)||!crtc.mode_valid)continue;
  struct drm_mode_fb_cmd2 fb={.fb_id=plane.fb_id};if(ioctl(fd,DRM_IOCTL_MODE_GETFB2,&fb))continue;
  uint64_t next=(uint64_t)fb.width*fb.height;
  if(next>area){a36_frame_release_handles(fd,out);*out=fb;area=next;*crtc_id=plane.crtc_id;}else a36_frame_release_handles(fd,&fb);
 }
 return area?0:1;
}
static int a36_frame_nonuniform(const unsigned char *pixels,unsigned width,unsigned height,unsigned pitch){
 uint32_t colors[256];unsigned count=0;
 for(unsigned y=0;y<16;y++)for(unsigned x=0;x<16;x++){
  unsigned px=(unsigned)((uint64_t)(x+1)*width/17),py=(unsigned)((uint64_t)(y+1)*height/17);uint32_t color;
  memcpy(&color,pixels+(size_t)py*pitch+px*4,4);color&=0xffffffU;
  unsigned i=0;while(i<count&&colors[i]!=color)i++;if(i==count)colors[count++]=color;
 }
 return count>=8;
}

static int a36_frame_open(void) {
    int fd=open("/dev/dri/card0",O_RDWR|O_CLOEXEC);
    if(fd<0)return -1;
    ioctl(fd,DRM_IOCTL_DROP_MASTER,0);
    struct drm_set_client_cap cap={.capability=DRM_CLIENT_CAP_UNIVERSAL_PLANES,.value=1};
    if(ioctl(fd,DRM_IOCTL_SET_CLIENT_CAP,&cap)){close(fd);return -1;}
    return fd;
}
static int a36_frame_baseline(void) {
    int fd=a36_frame_open(); if(fd<0)return 1;
    struct drm_mode_fb_cmd2 fb;uint32_t crtc=0;
    int rc=a36_frame_current(fd,&fb,&crtc);
    if(!rc){printf("%u\n",fb.fb_id);a36_frame_release_handles(fd,&fb);}
    close(fd);return rc;
}
static int a36_wait_guest_frame(const char *base,const char *limit) {
    char *end;errno=0;unsigned long baseline=strtoul(base,&end,10);
    if(errno||!*base||*end||!baseline||baseline>UINT32_MAX)return 2;
    errno=0;unsigned long timeout=strtoul(limit,&end,10);
    if(errno||!*limit||*end||!timeout||timeout>60000)return 2;
    int fd=a36_frame_open();if(fd<0)return 1;
    long long start=a36_frame_ms();if(start<0){close(fd);return 1;}
    while(a36_frame_ms()-start<(long long)timeout) {
        struct drm_mode_fb_cmd2 fb;uint32_t crtc=0;
        if(a36_frame_current(fd,&fb,&crtc)){usleep(16000);continue;}
        int rgb=fb.pixel_format==DRM_FORMAT_XRGB8888||fb.pixel_format==DRM_FORMAT_ARGB8888||
                fb.pixel_format==DRM_FORMAT_XBGR8888||fb.pixel_format==DRM_FORMAT_ABGR8888;
        if(fb.fb_id!=baseline&&rgb&&fb.width&&fb.height&&fb.width<=4096&&fb.height<=4096&&
           fb.pitches[0]>=fb.width*4&&fb.pitches[0]<=65536&&!fb.modifier[0]&&!fb.offsets[0]) {
            struct drm_prime_handle prime={.handle=fb.handles[0],.flags=DRM_CLOEXEC|DRM_RDWR};
            if(!ioctl(fd,DRM_IOCTL_PRIME_HANDLE_TO_FD,&prime)) {
                size_t size=(size_t)fb.pitches[0]*fb.height;
                unsigned char *map=mmap(NULL,size,PROT_READ,MAP_SHARED,prime.fd,0);
                if(map!=MAP_FAILED) {
                    int seen=a36_frame_nonuniform(map,fb.width,fb.height,fb.pitches[0]);
                    munmap(map,size);
                    if(seen){fprintf(stderr,"guest frame: boot_ms=%lld crtc=%u fb=%u size=%ux%u\n",a36_frame_ms(),crtc,fb.fb_id,fb.width,fb.height);close(prime.fd);a36_frame_release_handles(fd,&fb);close(fd);return 0;}
                }
                close(prime.fd);
            }
        }
        a36_frame_release_handles(fd,&fb);usleep(16000);
    }
    close(fd);fputs("guest frame: no new visible scanout before deadline\n",stderr);return 1;
}
