package session

import "testing"

func TestAccountBadge(t *testing.T) {
	for _, c := range []struct{ in, want string }{
		{"", ""},
		{"  ", ""},
		{" 2 ", "2"},
		{"AB", "AB"},
		{"가나", "가나"},
		{"🏠", "🏠"},
		{"👨‍👩‍👧", "👨‍👩‍👧"},
		{"👍🏽", "👍🏽"},
		{"🇰🇷", "🇰🇷"},
		{"🇰🇷🇺🇸", "🇰🇷🇺🇸"},
		{"é", "é"},
		{"icon:work", "icon:work"},
		{" icon:star_2 ", "icon:star_2"},
	} {
		if got, err := accountBadge(c.in); err != nil || got != c.want {
			t.Errorf("accountBadge(%q) = %q, %v; want %q", c.in, got, err, c.want)
		}
	}
	for _, in := range []string{"abc", "123", "A B", "🏠🏠🏠", "a\nb", "a\tb", "a\x00", "icon:", "icon:Work", "icon:a b", "icon:a-b", "icon:가", "icon:" + "aaaaaaaaaaaaaaaaaaaaaaaaa"} {
		if got, err := accountBadge(in); err == nil {
			t.Errorf("accountBadge(%q) = %q, want an error", in, got)
		}
	}
}
