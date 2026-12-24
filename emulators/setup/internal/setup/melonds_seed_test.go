package setup

import (
	"os"
	"strings"
	"testing"
)

func TestMelonDSSeed(t *testing.T) {
	const file = "retroarch-core-options.cfg"
	src := "../../../seed/retroarch/" + file
	b, err := os.ReadFile(src)
	must(t, err)
	want := map[string]string{
		"number_of_screen_layouts": "4", "screen_layout1": "top-bottom",
		"screen_layout2": "top", "screen_layout3": "left-right", "screen_layout4": "largescreen-top",
		"screen_gap": "0", "touch_mode": "auto", "show_cursor": "timeout", "cursor_timeout": "3",
		"audio_interpolation": "disabled", "boot_mode": "direct", "mic_input": "blow", "mic_input_active": "hold",
		"jit_enable": "enabled", "jit_block_size": "32", "jit_fast_memory": "enabled",
		"jit_branch_optimisations": "enabled", "jit_literal_optimisations": "enabled", "threaded_renderer": "enabled",
	}
	for k, v := range want {
		if cfgGet(src, "melonds_"+k) != v || strings.Count(string(b), "\nmelonds_"+k+" = ") != 1 {
			t.Errorf("wrong or duplicate melonds_%s", k)
		}
	}
	for _, k := range []string{"opengl_renderer", "screen_layout", "boot_directly"} {
		if cfgGet(src, "melonds_"+k) != "" {
			t.Errorf("classic key melonds_%s", k)
		}
	}
	for _, mode := range []string{"new", "managed", "custom"} {
		t.Run(mode, func(t *testing.T) {
			s, _ := newSetup(t, newFake())
			write(t, s.raCfg(), "savefiles_in_content_dir = \"true\"\n")
			write(t, s.raOwn()+"/installed", "")
			dst := s.raExt() + "/" + file
			base := s.Base + "/retroarch/" + file
			opt := s.raExt() + "/config/melonDS DS/"
			custom := "melonds_touch_mode = \"touch\"\n"
			for _, name := range []string{"melonDS DS.opt", "nds.opt", "Diamond.opt"} {
				write(t, opt+name, custom)
			}
			if mode != "new" {
				write(t, base, "melonds_touch_mode = \"joystick\"\n")
				s.SeedCoreOptions()
			}
			expected := string(b)
			if mode == "custom" {
				write(t, dst, custom)
				expected = custom
			}
			write(t, base, string(b))
			s.SeedCoreOptions()
			before := inode(t, dst)
			s.SeedCoreOptions()
			if read(t, dst) != expected || inode(t, dst) != before {
				t.Fatal("seed update or repeat")
			}
			if read(t, s.raCfg()) != "savefiles_in_content_dir = \"true\"\n" {
				t.Fatal("changed frontend")
			}
			for _, name := range []string{"melonDS DS.opt", "nds.opt", "Diamond.opt"} {
				if read(t, opt+name) != custom {
					t.Fatal(name)
				}
			}
		})
	}
}
