package agents

import (
	"regexp"
	"strings"

	"remotecl/server/internal/proto"
)

// codexCommands are Codex's own slash commands worth offering from a chat,
// in the order its popup lists them (codex-rs/tui/src/slash_command.rs).
// Terminal marks the ones that answer with a screen shown only in the
// TUI; IdleOnly the ones Codex refuses while a turn runs.
//
// Left out: new, clear, resume and fork unless sailboat follows Codex's
// threads (codexThreadCommands), side/btw, quit/exit, logout, app, tui, daemon, rc,
// archive, delete, worktree, cd, pwd, keymap, vim, theme, pets, title,
// statusline, raw, copy, mention, voice, ide, feedback, config,
// experimental, setup-default-sandbox, debug-config, import, memories,
// presets, daybreak, warnings, rollout, test-approval, apps, plugins and
// the debug-m-drop/debug-m-update debugging commands.
//
// Codex 0.172 has no custom prompts ($CODEX_HOME/prompts): its popup lists
// built-in commands and service tiers only (command_popup.rs CommandItem).
var codexCommands = []proto.SlashCommand{
	{Name: "model", Description: "모델과 추론 수준을 고릅니다", Hint: "[모델] [--reasoning=수준]", Terminal: true},
	{Name: "permissions", Description: "Codex가 할 수 있는 일을 고릅니다", Hint: "[:read-only|:workspace|:approve-for-me|:danger-full-access]", Terminal: true},
	{Name: "approve", Description: "자동 리뷰가 거부한 작업을 한 번 다시 허용합니다"},
	{Name: "skills", Description: "스킬을 봅니다", Terminal: true},
	{Name: "hooks", Description: "훅을 보고 관리합니다", Terminal: true},
	{Name: "review", Description: "지금 변경 사항을 리뷰합니다", Hint: "[지침]", IdleOnly: true},
	{Name: "rename", Description: "스레드 이름을 바꿉니다", Hint: "<이름>"},
	{Name: "init", Description: "이 프로젝트의 AGENTS.md를 씁니다", IdleOnly: true},
	{Name: "compact", Description: "대화를 요약해 컨텍스트를 비웁니다", IdleOnly: true},
	{Name: "recap", Description: "지금까지의 대화를 요약합니다", IdleOnly: true},
	{Name: "plan", Description: "Plan 모드로 바꿉니다", Hint: "[프롬프트]", IdleOnly: true},
	{Name: "goal", Description: "오래 걸리는 일의 목표를 정하거나 봅니다", Hint: "[목표]"},
	{Name: "agents", Description: "에이전트 명령 센터를 엽니다", Terminal: true},
	{Name: "export", Description: "대화를 마크다운으로 내보냅니다", Hint: "[경로]", IdleOnly: true},
	{Name: "diff", Description: "git diff를 봅니다 (추적 안 된 파일 포함)", Terminal: true},
	{Name: "status", Description: "세션 설정과 토큰 사용량을 봅니다", Terminal: true},
	{Name: "usage", Description: "계정 사용량을 봅니다", Terminal: true},
	{Name: "mcp", Description: "MCP 서버를 봅니다", Terminal: true},
	{Name: "ps", Description: "백그라운드 터미널을 봅니다", Terminal: true},
	{Name: "stop", Description: "백그라운드 터미널을 모두 멈춥니다"},
	{Name: "subagents", Description: "서브에이전트 화면으로 바꿉니다", Terminal: true},
}

// codexThreadCommands start or pick another thread: offered only when
// Codex's SessionStart hook tells sailboat which one it went to.
var codexThreadCommands = []proto.SlashCommand{
	{Name: "new", Description: "새 대화를 시작합니다"},
	{Name: "clear", Description: "화면을 지우고 새 대화를 시작합니다"},
	{Name: "fork", Description: "지금 대화를 갈라 새로 시작합니다"},
	{Name: "resume", Description: "저장된 대화를 이어 갑니다", Terminal: true},
}

// CodexCommands lists the slash commands for a Codex session in cwd
// running model: its own, then the service tiers the model offers
// ("/fast"), as Codex's popup adds them. followsThreads: sailboat follows
// Codex to another thread (its hooks run), so the commands that start
// one are offered too.
func CodexCommands(cwd, model string, followsThreads bool) []proto.SlashCommand {
	out := append([]proto.SlashCommand(nil), codexCommands...)
	if followsThreads {
		out = append(out, codexThreadCommands...)
	}
	if m, ok := FindCodexModel(model); ok {
		seen := map[string]bool{}
		for _, c := range out {
			seen[c.Name] = true
		}
		for _, t := range m.ServiceTiers {
			// Codex names the command after the tier, in lower case.
			name := strings.ToLower(t.Name)
			if name == "" || strings.ContainsAny(name, " \t/") || seen[name] {
				continue
			}
			seen[name] = true
			out = append(out, proto.SlashCommand{Name: name, Description: codexTierDescription(t)})
		}
	}
	return out
}

var codexSpeedUp = regexp.MustCompile(`^([0-9.]+)x speed(, increased usage)?$`)

// codexTierDescription says a service tier's description in Korean, where
// it is one Codex is known to give.
func codexTierDescription(t CodexTier) string {
	d := strings.TrimSpace(t.Description)
	if m := codexSpeedUp.FindStringSubmatch(d); m != nil {
		out := m[1] + "배 빠르게"
		if m[2] != "" {
			out += ", 사용량 증가"
		}
		return out
	}
	switch t.ID {
	case "ultrafast":
		return "가장 빠르게 답합니다 (지연에 민감한 작업용)"
	case "priority":
		return "더 빠르게 답합니다"
	}
	if d == "" {
		return t.Name
	}
	return d
}
