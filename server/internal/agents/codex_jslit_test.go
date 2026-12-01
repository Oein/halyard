package agents

import "testing"

// Exec scripts' arguments as Codex writes them: JavaScript, not JSON.
func TestJSLiteral(t *testing.T) {
	for _, c := range []struct{ in, want, rest string }{
		{`{plan:[{step:"alpha",status:"completed"},{step:"beta",status:"in_progress"}]});`, `{"plan":[{"status":"completed","step":"alpha"},{"status":"in_progress","step":"beta"}]}`, ");"},
		{"{ 'explanation': 'it\\'s two', plan: [ {step: `a \"b\"`, status: 'pending',}, ], }) ", `{"explanation":"it's two","plan":[{"status":"pending","step":"a \"b\""}]}`, ") "},
		{"{\n  // why\n  n: -1.5, ok: true, no: null, $x_1: [] /* end */ }", `{"$x_1":[],"n":-1.5,"no":null,"ok":true}`, ""},
		{`{"plan":[]}`, `{"plan":[]}`, ""},
	} {
		got, n, ok := jsLiteral(c.in)
		if !ok || string(got) != c.want || c.in[n:] != c.rest {
			t.Errorf("%q: %s %v rest %q", c.in, got, ok, c.in[n:])
		}
	}
	for _, in := range []string{"{plan}", "{plan: steps}", "{a: `x${y}`}", "{a: 1", "f({})", `{a: "x` + "\n" + `"}`} {
		if got, _, ok := jsLiteral(in); ok {
			t.Errorf("%q taken: %s", in, got)
		}
	}
}
