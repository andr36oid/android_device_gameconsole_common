package setup

import (
	"os"
	"strings"
	"testing"
)

// Clone issue 22: NES alone looked like a blurry composite picture. Our Nestopia build
// defaults its Blargg NTSC filter to Composite Video and RetroArch had copied that into
// config/Nestopia/*.opt.
func TestNestopiaPictureTurnsTheCompositeFilterOffOnce(t *testing.T) {
	f := newFake()
	s, _ := newSetup(t, f)
	dir := s.raExt() + "/config/Nestopia"
	core := dir + "/Nestopia.opt"
	game := dir + "/Super Mario Bros. (World).opt"
	other := s.raExt() + "/config/FCEUmm/FCEUmm.opt"
	write(t, core, "nestopia_aspect = \"auto\"\nnestopia_blargg_ntsc_filter = \"composite\"\nnestopia_palette = \"royaltea\"\n")
	write(t, game, "nestopia_blargg_ntsc_filter = \"composite\"\n")
	write(t, other, "fceumm_ntsc_filter = \"composite\"\n")

	// not while RetroArch runs: it writes the files again when it closes
	f.handlers["pidof"] = func([]string) (string, error) { return "42", nil }
	s.NestopiaPicture()
	if !strings.Contains(read(t, core), `"composite"`) {
		t.Fatal("changed while RetroArch runs")
	}
	f.handlers["pidof"] = newFake().handlers["pidof"]

	s.NestopiaPicture()
	if got := read(t, core); got != "nestopia_aspect = \"auto\"\nnestopia_blargg_ntsc_filter = \"disabled\"\nnestopia_palette = \"royaltea\"\n" {
		t.Fatalf("core options:\n%s", got)
	}
	if got := read(t, game); got != "nestopia_blargg_ntsc_filter = \"disabled\"\n" {
		t.Fatalf("game options:\n%s", got)
	}
	if got := read(t, other); !strings.Contains(got, `"composite"`) {
		t.Fatal("another core's options changed")
	}

	// once: a user who chooses the composite look again keeps it
	write(t, core, "nestopia_blargg_ntsc_filter = \"composite\"\n")
	s.NestopiaPicture()
	if !strings.Contains(read(t, core), `"composite"`) {
		t.Fatal("the user's own choice was undone")
	}
}

func TestTheSeededCoreOptionsKeepNestopiaSharp(t *testing.T) {
	b, err := os.ReadFile("../../../seed/retroarch/retroarch-core-options.cfg")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), "\nnestopia_blargg_ntsc_filter = \"disabled\"\n") {
		t.Fatal("the seed does not turn Nestopia's NTSC filter off")
	}
}
