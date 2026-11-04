package session

import (
	"fmt"
	"slices"
	"strings"
	"testing"

	"remotecl/server/internal/proto"
)

func TestParseRepos(t *testing.T) {
	repos, err := parseRepos([]byte(`{"full_name":"me/a","name":"a","owner":"me","private":true,"description":null,"language":"Go","updated_at":"2026-11-03T01:52:21Z"}
{"full_name":"org/b","name":"b","owner":"org","private":false,"description":"b repo","language":null,"updated_at":"2026-11-02T01:52:21Z"}
`))
	if err != nil {
		t.Fatal(err)
	}
	if len(repos) != 2 {
		t.Fatalf("got %d repos", len(repos))
	}
	if r := repos[0]; r.FullName != "me/a" || !r.Private || r.Language != "Go" || r.Description != "" || r.UpdatedAt.IsZero() {
		t.Fatalf("first: %+v", r)
	}
	if r := repos[1]; r.Owner != "org" || r.Private || r.Description != "b repo" || r.Language != "" {
		t.Fatalf("second: %+v", r)
	}
	if repos, err := parseRepos(nil); err != nil || repos == nil || len(repos) != 0 {
		t.Fatalf("empty: %v %v", repos, err)
	}
	if _, err := parseRepos([]byte(`{"full_name":`)); err == nil {
		t.Fatal("cut-off output should fail")
	}
}

func TestRepoListing(t *testing.T) {
	for _, tc := range []struct {
		p    proto.GitHubReposParams
		want string
	}{
		{proto.GitHubReposParams{Owner: "me", Kind: "user", Page: 2}, "user/repos?affiliation=owner&sort=updated&per_page=30&page=2"},
		{proto.GitHubReposParams{Owner: "acme", Kind: "org"}, "orgs/acme/repos?sort=updated&per_page=30&page=1"},
		{proto.GitHubReposParams{Owner: "acme", Kind: "org", Query: " api  ", Page: 3}, "q=api user:acme fork:true"},
		{proto.GitHubReposParams{Kind: "shared", Query: "ignored here"}, "affiliation=collaborator"},
	} {
		args, err := repoListing(tc.p)
		if err != nil {
			t.Fatalf("%+v: %v", tc.p, err)
		}
		if !slices.ContainsFunc(args, func(a string) bool { return strings.Contains(a, tc.want) }) {
			t.Errorf("%+v: %q has no %q", tc.p, args, tc.want)
		}
	}
	for _, p := range []proto.GitHubReposParams{
		{Owner: "../user", Kind: "org"},
		{Owner: "", Kind: "org"},
		{Owner: "a?b", Kind: "user"},
		{Owner: "me", Kind: "other"},
	} {
		if args, err := repoListing(p); err == nil {
			t.Errorf("%+v should be refused, got %q", p, args)
		}
	}
}

func TestSharedPage(t *testing.T) {
	var repos []proto.GitHubRepo
	for i := range 65 {
		repos = append(repos, proto.GitHubRepo{FullName: fmt.Sprintf("o/r%d", i)})
	}
	repos[64].Description = "Needle"
	for _, tc := range []struct {
		query string
		page  int
		n     int
		more  bool
	}{
		{"", 0, 30, true},
		{"", 2, 30, true},
		{"", 3, 5, false},
		{"", 4, 0, false},
		{"needle", 1, 1, false},
		{"nothing", 1, 0, false},
	} {
		got := sharedPage(repos, tc.query, tc.page)
		if len(got.Repos) != tc.n || got.More != tc.more {
			t.Errorf("%q page %d: %d repos, more %v", tc.query, tc.page, len(got.Repos), got.More)
		}
	}
}
