package session

import (
	"context"
	"encoding/json"
	"errors"
	"os/exec"
	"regexp"
	"strings"
	"time"

	"remotecl/server/internal/proto"
)

// GitHub access goes through the gh CLI and its login on this server;
// the app never handles a GitHub token.

var ghRepoName = regexp.MustCompile(`^[A-Za-z0-9-]+/[A-Za-z0-9._-]+$`)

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

// GitHubRepos lists the repositories of the logged-in account, newest
// first, marking those already cloned into a project.
func (m *Manager) GitHubRepos(ctx context.Context) ([]proto.GitHubRepo, error) {
	out, err := gh(ctx, "repo", "list", "--limit", "300",
		"--json", "nameWithOwner,name,owner,isPrivate,description,primaryLanguage,updatedAt")
	if err != nil {
		return nil, err
	}
	var raw []struct {
		NameWithOwner string `json:"nameWithOwner"`
		Name          string `json:"name"`
		Owner         struct {
			Login string `json:"login"`
		} `json:"owner"`
		IsPrivate       bool   `json:"isPrivate"`
		Description     string `json:"description"`
		PrimaryLanguage *struct {
			Name string `json:"name"`
		} `json:"primaryLanguage"`
		UpdatedAt time.Time `json:"updatedAt"`
	}
	if err := json.Unmarshal(out, &raw); err != nil {
		return nil, err
	}
	cloned := m.clonedRepos()
	repos := make([]proto.GitHubRepo, 0, len(raw))
	for _, r := range raw {
		lang := ""
		if r.PrimaryLanguage != nil {
			lang = r.PrimaryLanguage.Name
		}
		repos = append(repos, proto.GitHubRepo{
			FullName: r.NameWithOwner, Name: r.Name, Owner: r.Owner.Login, Private: r.IsPrivate,
			Description: r.Description, Language: lang, UpdatedAt: r.UpdatedAt,
			ProjectID: cloned[strings.ToLower(r.NameWithOwner)],
		})
	}
	return repos, nil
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
