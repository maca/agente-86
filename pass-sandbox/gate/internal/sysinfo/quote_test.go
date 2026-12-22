package sysinfo

import "testing"

func TestQuoteArg(t *testing.T) {
	cases := []struct{ in, want string }{
		{"plain", "plain"},
		{"a/b-c.d", "a/b-c.d"},
		{"", "''"},
		{"two words", "'two words'"},
		{"it's", `'it'\''s'`},
		{"line1\nline2", `'line1\nline2'`},
		{"ring\x1b[2K", `'ring\x1b[2K'`},
	}
	for _, c := range cases {
		if got := QuoteArg(c.in); got != c.want {
			t.Errorf("QuoteArg(%q) = %q, want %q", c.in, got, c.want)
		}
	}
}

// The pane copy keeps a newline a newline; the Assuan copy (above) must not.
func TestQuoteArgPrettyKeepsNewlines(t *testing.T) {
	if got := QuoteArgPretty("a\nb"); got != "'a\nb'" {
		t.Errorf("QuoteArgPretty(%q) = %q, want %q", "a\nb", got, "'a\nb'")
	}
	if got := QuoteArgPretty("ring\x1b[2K"); got != `'ring\x1b[2K'` {
		t.Errorf("QuoteArgPretty(esc) = %q", got)
	}
}
