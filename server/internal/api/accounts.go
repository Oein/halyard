package api

import (
	"context"

	"remotecl/server/internal/claude"
	"remotecl/server/internal/proto"
)

// The Claude accounts are the owner's alone: none of these methods has a
// rule in guestRules, so guard refuses a guest before it gets here.

// handleAccounts answers account.* and session.setAccount.
func (c *client) handleAccounts(req proto.Request) (any, error) {
	m := c.hub.mgr
	switch req.Method {
	case "account.list":
		p, err := decode[proto.AccountListParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.Accounts(c.ctx, p.Refresh), nil
	case "account.login":
		p, err := decode[proto.AccountLoginParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.StartLogin(p)
	case "account.loginCode":
		p, err := decode[proto.AccountLoginCodeParams](req.Params)
		if err != nil {
			return nil, err
		}
		// Not c.ctx: an app that goes away while the code is tried must not
		// leave the account half made.
		return m.FinishLogin(context.Background(), p.ID, p.Code)
	case "account.loginCancel":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return empty{}, m.CancelLogin(p.ID)
	case "account.rename":
		p, err := decode[proto.AccountRenameParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.RenameAccount(p.ID, p.Label)
	case "account.setBadge":
		p, err := decode[proto.AccountSetBadgeParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.SetAccountBadge(p.ID, p.Badge, p.Color)
	case "account.setDefault":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.SetDefaultAccount(c.ctx, p.ID)
	case "account.setDisabled":
		p, err := decode[proto.AccountSetDisabledParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.SetAccountDisabled(c.ctx, p.ID, p.Disabled)
	case "account.remove":
		p, err := decode[proto.IDParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.RemoveAccount(context.Background(), p.ID)
	case "session.setAccount":
		p, err := decode[proto.SessionSetAccountParams](req.Params)
		if err != nil {
			return nil, err
		}
		return m.SetSessionAccount(context.Background(), p)
	}
	return nil, &proto.Error{Code: proto.ErrBadRequest, Message: "unknown method " + req.Method}
}

// AccountsChanged implements session.AccountsNotifier.
func (h *Hub) AccountsChanged(list proto.AccountList) {
	h.eachOwner(func(c *client) { c.push(proto.PushAccountsChanged, list) })
}

// accountsCapability tells the owner's apps that the server keeps several
// accounts. A guest's are told nothing.
func accountsCapability(c *client, info *proto.ServerInfo) {
	if !c.guest {
		info.Accounts, info.AccountsProblem = true, claude.AccountsProblem()
		info.AccountBadges, info.AccountsDisable, info.UsageHistory = true, true, true
		info.AccountBadgeColors = true
	}
}
