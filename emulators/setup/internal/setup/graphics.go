package setup

import (
	"andr36oid/gcsetup/internal/sys"
	"os"
	"regexp"
)

// Existing settings survive a Vulkan-capable image, including a user's OpenGL choice.
// A retained Vulkan choice cannot run on a GLES-only image and is repaired each start.
func (s *Setup) ensureRetroArchGraphics() {
	if !s.androidData() {
		return
	}
	cfg := s.raCfg()
	if err := s.recoverConfigInPlace(cfg); err != nil {
		s.Log("recovering RetroArch's config failed: %v", err)
		return
	}
	if s.hasVulkan() {
		return
	}
	if cfgGet(cfg, "video_driver") != "vulkan" {
		return
	}
	if err := s.cfgSet(cfg, "video_driver", "gl"); err != nil {
		s.Log("restoring RetroArch's OpenGL renderer failed: %v", err)
	} else {
		s.Log("RetroArch uses OpenGL because this image has no Vulkan driver")
	}
}

var ppVulkanBackendRe = regexp.MustCompile(`(?m)^[ \t]*GraphicsBackend[ \t]*=[ \t]*3(?:[ \t]*\([^\r\n]*\))?[ \t]*\r?$`)

func (s *Setup) ensurePPSSPPGraphics(pkg string) {
	if !s.androidData() {
		return
	}
	root := s.ppMemstick(pkg)
	if root == "" {
		return
	}
	ini := root + "/PSP/SYSTEM/ppsspp.ini"
	if err := s.recoverConfigInPlace(ini); err != nil {
		s.Log("recovering PPSSPP's config failed: %v", err)
		return
	}
	if s.hasVulkan() {
		return
	}
	if !sys.IsFile(ini) {
		return
	}
	old, err := os.ReadFile(ini)
	if err != nil {
		return
	}
	replacement := ppVulkanBackendRe.ReplaceAll(old, []byte("GraphicsBackend = 0 (OPENGL)"))
	if string(old) == string(replacement) {
		return
	}
	if err := s.rewriteConfigInPlace(ini, old, replacement); err != nil {
		s.Log("restoring PPSSPP's OpenGL renderer failed: %v", err)
	} else {
		s.Log("PPSSPP uses OpenGL because this image has no Vulkan driver")
	}
}
