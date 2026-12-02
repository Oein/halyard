package session

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"os/exec"
)

// codexAppRequest makes one read-only request over Codex's stdio app server.
func codexAppRequest(ctx context.Context, path, cwd, method string, params any, configArgs ...string) (json.RawMessage, error) {
	args := append([]string{"-c", "approval_policy=never"}, configArgs...)
	cmd := exec.CommandContext(ctx, path, append(args, "app-server")...)
	cmd.Dir = cwd
	in, err := cmd.StdinPipe()
	if err != nil {
		return nil, err
	}
	defer in.Close()
	out, err := cmd.StdoutPipe()
	if err != nil {
		return nil, err
	}
	defer out.Close()
	stopRead := context.AfterFunc(ctx, func() { _ = out.Close() })
	defer stopRead()
	if err := cmd.Start(); err != nil {
		return nil, err
	}
	defer func() {
		_ = cmd.Process.Kill()
		_ = cmd.Wait()
	}()

	scanner := bufio.NewScanner(out)
	scanner.Buffer(make([]byte, 64<<10), 8<<20)
	encoder := json.NewEncoder(in)
	send := func(id int, method string, params any) error {
		message := map[string]any{"jsonrpc": "2.0", "method": method}
		if id != 0 {
			message["id"] = id
		}
		if params != nil {
			message["params"] = params
		}
		return encoder.Encode(message)
	}
	read := func(id int) (json.RawMessage, error) {
		for scanner.Scan() {
			var response struct {
				ID     int             `json:"id"`
				Result json.RawMessage `json:"result"`
				Error  *struct {
					Message string `json:"message"`
				} `json:"error"`
			}
			if json.Unmarshal(scanner.Bytes(), &response) != nil || response.ID != id {
				continue
			}
			if response.Error != nil {
				return nil, errors.New(response.Error.Message)
			}
			return response.Result, nil
		}
		if err := ctx.Err(); err != nil {
			return nil, err
		}
		if err := scanner.Err(); err != nil {
			return nil, err
		}
		return nil, errors.New("codex app-server ended without a response")
	}
	client := map[string]any{"clientInfo": map[string]string{"name": "halyard", "version": "1.0.0"}}
	if err := send(1, "initialize", client); err != nil {
		return nil, err
	}
	if _, err := read(1); err != nil {
		return nil, err
	}
	if err := send(0, "initialized", nil); err != nil {
		return nil, err
	}
	if err := send(2, method, params); err != nil {
		return nil, err
	}
	return read(2)
}
