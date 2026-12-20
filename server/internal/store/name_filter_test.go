package store

import "testing"

func TestBlockedUsername(t *testing.T) {
	for _, name := range []string{
		"pedo", "Pedo_Hunter", "p3d0", "paedo.lover", "jailbait99", "pre_teen_pics", "pthc",
		"Child.Porn", "lolicon", "selling_cp", "kidp0rn",
		"al_qaeda", "islamic.state", "Daesh", "jihadist", "heil_hitler", "h1tler", "sieg_heil",
		"white-power", "KKK", "neo_nazi", "school_shooter",
	} {
		if !BlockedUsername(name) {
			t.Errorf("%q should be blocked", name)
		}
	}
	for _, name := range []string{
		"ethan", "morgan", "torpedo_fan", "pedometer", "stepped_on", "dropped_out", "pedro",
		"speedo", "nazir", "crisis", "thunderage", "comics_amy", "lollipop", "teen_titans_fan",
		"kitchen", "isis_garden",
	} {
		if BlockedUsername(name) {
			t.Errorf("%q should be allowed", name)
		}
	}
}
