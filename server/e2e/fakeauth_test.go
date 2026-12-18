package e2e

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"remotecl/server/internal/claude"
)

// fakeAuth imitates "claude auth login|status|logout" (2.1.352, without a
// terminal): the login lives in the config dir, its tokens in
// .credentials.json and whose it is in .claude.json. The code "code-kim"
// logs in as kim@example.test, with tokens that tests look for where they
// must not be.
func fakeAuth(args []string) {
	creds := filepath.Join(claude.ConfigDir(), ".credentials.json")
	config := filepath.Join(claude.ConfigDir(), ".claude.json")
	switch args[0] {
	case "login":
		if os.Getenv("BROWSER") != "true" {
			fmt.Println("opened a browser on the server")
			os.Exit(1)
		}
		fmt.Println("Opening browser to sign in…")
		fmt.Println("If the browser didn't open, visit:")
		fmt.Println("https://claude.ai/oauth/authorize?code=true&client_id=fake&login=" + strings.Join(args[1:], "+"))
		fmt.Print("Paste code here if prompted > ")
		line, err := bufio.NewReader(os.Stdin).ReadString('\n')
		if err != nil {
			select {} // like Claude Code, it waits on
		}
		code := strings.TrimSpace(line)
		name, ok := strings.CutPrefix(code, "code-")
		if !ok {
			fmt.Printf("Couldn't log in: That code wasn't accepted (%s, sk-ant-ort01-fake).\n", code)
			os.Exit(1)
		}
		fakeLogin(creds, config, name)
		fmt.Println("Login successful.")
	case "status":
		name := fakeAccount(creds)
		if name == "" {
			fmt.Println(`{"loggedIn": false, "authMethod": "none"}`)
			os.Exit(1)
		}
		b, _ := json.Marshal(map[string]any{
			"loggedIn": true, "authMethod": "claude.ai", "email": name + "@example.test", "orgId": "org-" + name,
			"orgName": name + "'s Organization", "subscriptionType": "max", "loginExpiresAt": time.Now().Add(720 * time.Hour),
		})
		fmt.Println(string(b))
	case "logout":
		_ = os.WriteFile(claude.ConfigDir()+".logout", []byte(fakeAccount(creds)), 0o600)
		_ = os.Remove(creds)
		fmt.Println("Successfully logged out from your Anthropic account.")
	}
}

func fakeLogin(creds, config, name string) {
	b, _ := json.Marshal(map[string]any{"claudeAiOauth": map[string]any{
		"accessToken": "fake-at-" + name, "refreshToken": "fake-rt-" + name, "fakeName": name}})
	_ = os.MkdirAll(filepath.Dir(creds), 0o700)
	_ = os.WriteFile(creds, b, 0o600)
	cfg := map[string]any{}
	b, _ = os.ReadFile(config)
	_ = json.Unmarshal(b, &cfg)
	cfg["oauthAccount"] = map[string]any{"emailAddress": name + "@example.test"}
	b, _ = json.Marshal(cfg)
	_ = os.WriteFile(config, b, 0o600)
}

func fakeAccount(creds string) string {
	var c struct {
		OAuth struct {
			Name string `json:"fakeName"`
		} `json:"claudeAiOauth"`
	}
	b, _ := os.ReadFile(creds)
	_ = json.Unmarshal(b, &c)
	return c.OAuth.Name
}

// fakeWhoami is the account a session's requests would go out on.
func fakeWhoami() string {
	if os.Getenv("ANTHROPIC_API_KEY") != "" {
		return "the API key"
	}
	if name := fakeAccount(filepath.Join(claude.ConfigDir(), ".credentials.json")); name != "" {
		return name
	}
	return "none"
}
