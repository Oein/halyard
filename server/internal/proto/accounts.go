package proto

import "time"

// Claude accounts (account.*): the Claude logins on the server, one of
// which each Claude Code session runs on. Only the owner's devices reach
// them. Tokens never appear in any of these messages.

// PushAccountsChanged carries an AccountList, to owners only.
const PushAccountsChanged = "accounts.changed"

// MainAccount is the id of the account Claude Code has on the server
// itself: the login a claude run in a terminal there uses.
const MainAccount = "main"

// Account states.
const (
	AccountOK        = "ok"        // logged in, as far as the server can tell
	AccountSignedOut = "signedOut" // never logged in, logged out, or the login ended
	AccountUnknown   = "unknown"   // could not be checked
)

// AccountInfo is a Claude login on the server.
type AccountInfo struct {
	ID string `json:"id"`
	// Label is the name its owner gave it; empty: show Email.
	Label string `json:"label,omitempty"`
	// Badge marks the account on its Claude icon: empty for none, up to two
	// characters (a number, letters, an emoji), or "icon:<name>" for one
	// of the app's own icons. An app that does not know the name draws none.
	Badge string `json:"badge,omitempty"`
	// BadgeColor is the badge's background, "#rrggbb"; empty: the app's
	// accent color.
	BadgeColor string `json:"badgeColor,omitempty"`
	Email      string `json:"email,omitempty"`
	Org        string `json:"org,omitempty"`
	Plan       string `json:"plan,omitempty"` // pro, max, team, …, as Claude Code says
	State      string `json:"state"`
	// AuthMethod is set when something else than a claude.ai login is in
	// use (an API key in Claude Code's settings, say).
	AuthMethod string `json:"authMethod,omitempty"`
	// ExpiresAt is when the login has to be renewed, when known.
	ExpiresAt *time.Time `json:"expiresAt,omitempty"`
	// Usage is the account's limits as Claude Code last said them, to the
	// server itself or in a session's statusline.
	Usage   []UsageWindow `json:"usage,omitempty"`
	UsageAt *time.Time    `json:"usageAt,omitempty"`
	// UsageError is why the last time the server asked for them failed;
	// empty after one that did not.
	UsageError string `json:"usageError,omitempty"`
	// Disabled: the owner turned it off in the app. Its login is as it was.
	Disabled bool `json:"disabled,omitempty"`
}

// AccountList answers account.list.
type AccountList struct {
	Accounts []AccountInfo `json:"accounts"` // MainAccount first
	// Default is the account new sessions run on.
	Default string `json:"default"`
	// Login is the login under way, if any: an app that was closed in the
	// middle goes on with it.
	Login *AccountLogin `json:"login,omitempty"`
}

// AccountLogin is a login under way (account.login): the user opens URL in
// any browser, signs in, and gives the code shown there to
// account.loginCode.
type AccountLogin struct {
	ID  string `json:"id"`
	URL string `json:"url"`
	// Account is the account being logged in again; empty: a new one.
	Account string    `json:"account,omitempty"`
	Expires time.Time `json:"expires"`
}

type AccountListParams struct {
	// Refresh asks Claude Code about each login now.
	Refresh bool `json:"refresh,omitempty"`
}

// AccountLoginParams starts a login: of a new account, named Label, or of
// Account again.
type AccountLoginParams struct {
	Account string `json:"account,omitempty"`
	Label   string `json:"label,omitempty"`
}

type AccountLoginCodeParams struct {
	ID   string `json:"id"`
	Code string `json:"code"`
}

type AccountRenameParams struct {
	ID    string `json:"id"`
	Label string `json:"label"`
}

type AccountSetBadgeParams struct {
	ID    string `json:"id"`
	Badge string `json:"badge"`
	// Color, when sent, sets AccountInfo.BadgeColor; empty: the default.
	Color *string `json:"color,omitempty"`
}

// AccountSetDisabledParams turns an account off or on again (account.setDisabled).
type AccountSetDisabledParams struct {
	ID       string `json:"id"`
	Disabled bool   `json:"disabled"`
}

// AccountRemoveResult answers account.remove. Revoked is false when
// Anthropic did not confirm that the login has ended: it is gone from the
// server all the same.
type AccountRemoveResult struct {
	Revoked bool `json:"revoked"`
}

// SessionSetAccountParams has a session run on Account. A running session
// changes only by starting again, which Restart asks for; it has to be
// idle then.
type SessionSetAccountParams struct {
	ID      string `json:"id"`
	Account string `json:"account"`
	Restart bool   `json:"restart,omitempty"`
}
