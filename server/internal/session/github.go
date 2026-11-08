package session

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os/exec"
	"regexp"
	"strconv"
	"strings"
	"time"

	"remotecl/server/internal/proto"
)

// GitHub access goes through the gh CLI and its login on this server;
// the app never handles a GitHub token.

var (
	ghRepoName  = regexp.MustCompile(`^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$`)
	ghOwnerName = regexp.MustCompile(`^[A-Za-z0-9-]+$`)
)

func gh(ctx context.Context, args ...string) ([]byte, error) {
	ctx, cancel := context.WithTimeout(ctx, 30*time.Second)
	defer cancel()
	out, err := exec.CommandContext(ctx, "gh", args...).Output()
	if err != nil {
		var ee *exec.ExitError
		if errors.As(err, &ee) && len(ee.Stderr) > 0 {
			return nil, errors.New(strings.TrimSpace(string(ee.Stderr)))
		}
		if errors.Is(err, exec.ErrNotFound) {
			return nil, errors.New("gh is not installed on the server")
		}
		return nil, err
	}
	return out, nil
}

// GitHubStatus reports which account gh is logged in as.
func GitHubStatus(ctx context.Context) proto.GitHubStatus {
	out, err := gh(ctx, "api", "user", "--jq", ".login")
	if err != nil {
		return proto.GitHubStatus{Error: err.Error() + " (run gh auth login on the server)"}
	}
	return proto.GitHubStatus{LoggedIn: true, Login: strings.TrimSpace(string(out))}
}

// GitHubOwners lists where repositories can be browsed from: the
// account, its organizations, and what others shared with it.
func GitHubOwners(ctx context.Context) ([]proto.GitHubOwner, error) {
	login, err := gh(ctx, "api", "user", "--jq", ".login")
	if err != nil {
		return nil, err
	}
	orgs, err := gh(ctx, "api", "--paginate", "user/orgs?per_page=100", "--jq", ".[].login")
	if err != nil {
		return nil, err
	}
	owners := []proto.GitHubOwner{{Login: strings.TrimSpace(string(login)), Kind: proto.GitHubOwnerUser}}
	for _, o := range strings.Fields(string(orgs)) {
		owners = append(owners, proto.GitHubOwner{Login: o, Kind: proto.GitHubOwnerOrg})
	}
	return append(owners, proto.GitHubOwner{Kind: proto.GitHubOwnerShared}), nil
}

const (
	ghPageSize = 30
	// GitHub's search stops at this many results.
	ghSearchMax = 1000
	ghRepoJSON  = `{full_name, name, owner: .owner.login, private, description, language, updated_at}`
)

// repoListing is the gh command for one page of an owner's repositories.
// Shared repositories have no search of their own, and are few: they are
// fetched whole and cut down by sharedPage.
func repoListing(p proto.GitHubReposParams) ([]string, error) {
	if p.Kind != proto.GitHubOwnerShared && !ghOwnerName.MatchString(p.Owner) {
		return nil, fmt.Errorf("bad owner %q", p.Owner)
	}
	page := strconv.Itoa(max(p.Page, 1))
	size := strconv.Itoa(ghPageSize)
	listed := func(path string) []string { return []string{"api", path, "--jq", ".[] | " + ghRepoJSON} }
	query := strings.TrimSpace(p.Query)
	switch {
	case p.Kind == proto.GitHubOwnerShared:
		return []string{"api", "--paginate", "user/repos?per_page=100&sort=updated&affiliation=collaborator",
			"--jq", ".[] | " + ghRepoJSON}, nil
	case p.Kind != proto.GitHubOwnerUser && p.Kind != proto.GitHubOwnerOrg:
		return nil, fmt.Errorf("bad kind %q", p.Kind)
	case query != "":
		// Forks are left out of a search unless asked for.
		return []string{"api", "-X", "GET", "search/repositories",
			"-f", "q=" + query + " user:" + p.Owner + " fork:true",
			"-f", "per_page=" + size, "-f", "page=" + page,
			"--jq", ".items[] | " + ghRepoJSON}, nil
	case p.Kind == proto.GitHubOwnerUser:
		return listed("user/repos?affiliation=owner&sort=updated&per_page=" + size + "&page=" + page), nil
	default:
		return listed("orgs/" + p.Owner + "/repos?sort=updated&per_page=" + size + "&page=" + page), nil
	}
}

// sharedPage is one page of the shared repositories matching query.
func sharedPage(repos []proto.GitHubRepo, query string, page int) proto.GitHubRepoPage {
	q := strings.ToLower(strings.TrimSpace(query))
	found := make([]proto.GitHubRepo, 0, len(repos))
	for _, r := range repos {
		if strings.Contains(strings.ToLower(r.FullName+" "+r.Description), q) {
			found = append(found, r)
		}
	}
	end := min(max(page, 1)*ghPageSize, len(found))
	return proto.GitHubRepoPage{Repos: found[min(end, (max(page, 1)-1)*ghPageSize):end], More: end < len(found)}
}

// GitHubRepos returns one page of an owner's repositories, recently
// updated first (best match when searching), marking those already
// cloned into a project.
func (m *Manager) GitHubRepos(ctx context.Context, p proto.GitHubReposParams) (proto.GitHubRepoPage, error) {
	args, err := repoListing(p)
	if err != nil {
		return proto.GitHubRepoPage{}, err
	}
	out, err := gh(ctx, args...)
	if err != nil {
		return proto.GitHubRepoPage{}, err
	}
	repos, err := parseRepos(out)
	if err != nil {
		return proto.GitHubRepoPage{}, err
	}
	res := proto.GitHubRepoPage{Repos: repos, More: len(repos) == ghPageSize && max(p.Page, 1)*ghPageSize < ghSearchMax}
	if p.Kind == proto.GitHubOwnerShared {
		res = sharedPage(repos, p.Query, p.Page)
	}
	cloned := m.clonedRepos()
	for i := range res.Repos {
		res.Repos[i].ProjectID = cloned[strings.ToLower(res.Repos[i].FullName)]
	}
	return res, nil
}

// GitHubReposLegacy answers apps that ask for github.repos without an
// owner: the account's own repositories, recently updated first, as one
// list.
func (m *Manager) GitHubReposLegacy(ctx context.Context) ([]proto.GitHubRepo, error) {
	out, err := gh(ctx, "api", "user/repos?affiliation=owner&sort=updated&per_page=100", "--jq", ".[] | "+ghRepoJSON)
	if err != nil {
		return nil, err
	}
	repos, err := parseRepos(out)
	if err != nil {
		return nil, err
	}
	cloned := m.clonedRepos()
	for i := range repos {
		repos[i].ProjectID = cloned[strings.ToLower(repos[i].FullName)]
	}
	return repos, nil
}

// parseRepos reads a listing of one JSON object per repository.
func parseRepos(out []byte) ([]proto.GitHubRepo, error) {
	repos := []proto.GitHubRepo{}
	for dec := json.NewDecoder(bytes.NewReader(out)); ; {
		var r struct {
			FullName    string    `json:"full_name"`
			Name        string    `json:"name"`
			Owner       string    `json:"owner"`
			Private     bool      `json:"private"`
			Description string    `json:"description"`
			Language    string    `json:"language"`
			UpdatedAt   time.Time `json:"updated_at"`
		}
		if err := dec.Decode(&r); errors.Is(err, io.EOF) {
			return repos, nil
		} else if err != nil {
			return nil, err
		}
		repos = append(repos, proto.GitHubRepo{
			FullName: r.FullName, Name: r.Name, Owner: r.Owner, Private: r.Private,
			Description: r.Description, Language: r.Language, UpdatedAt: r.UpdatedAt,
		})
	}
}

var githubRemote = regexp.MustCompile(`github\.com[:/]([^/]+/[^/]+?)(\.git)?/?$`)

// clonedRepos maps "owner/name" (lower case) to the project cloned from it.
func (m *Manager) clonedRepos() map[string]string {
	out := map[string]string{}
	for _, p := range m.store.Projects() {
		b, err := exec.Command("git", "-C", p.Path, "remote", "get-url", "origin").Output()
		if err != nil {
			continue
		}
		if mm := githubRemote.FindStringSubmatch(strings.TrimSpace(string(b))); mm != nil {
			out[strings.ToLower(mm[1])] = p.ID
		}
	}
	return out
}
