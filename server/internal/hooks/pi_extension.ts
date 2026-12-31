// Written by sailboat for one pi session and loaded with "pi -e": it tells
// sailboat what the session does and asks it before tools run. It talks
// through "sailboat hook <Event>", as Claude Code's hooks do.
import { spawn } from "node:child_process";

const SELF: string = __SELF__;
const LINK: string[] = __LINK__;

function hook(event: string, payload: object, signal?: AbortSignal): Promise<string> {
	return new Promise((resolve) => {
		try {
			const child = spawn(SELF, ["hook", event, ...LINK], { stdio: ["pipe", "pipe", "ignore"], signal });
			let out = "";
			child.stdout.on("data", (d) => (out += d));
			child.on("error", () => resolve(""));
			child.on("close", () => resolve(out));
			child.stdin.on("error", () => {});
			child.stdin.end(JSON.stringify(payload));
		} catch {
			resolve("");
		}
	});
}

export default function (pi: any) {
	// Reports go one after another, so they arrive in order.
	let queue: Promise<unknown> = Promise.resolve();
	const report = (event: string, payload: object) => {
		queue = queue.then(() => hook(event, payload));
		return queue;
	};
	const about = (ctx: any) => ({
		session_id: ctx.sessionManager.getSessionId(),
		transcript_path: ctx.sessionManager.getSessionFile() ?? "",
		cwd: ctx.cwd,
		model: ctx.model ? `${ctx.model.provider}/${ctx.model.id}` : "",
		thinking_level: pi.getThinkingLevel?.() ?? "",
	});
	const status = (ctx: any) => {
		const u = ctx.getContextUsage?.();
		// As Claude Code's statusline payload, which the apps read.
		report("Status", {
			status: {
				model: { display_name: ctx.model?.name ?? ctx.model?.id ?? "" },
				context_window: {
					used_percentage: u?.percent ?? null,
					context_window_size: u?.contextWindow ?? null,
					current_tokens: u?.tokens ?? null,
				},
			},
		});
	};
	const textOf = (m: any): string =>
		Array.isArray(m?.content)
			? m.content.filter((c: any) => c.type === "text").map((c: any) => c.text).join("\n")
			: "";

	// The thinking levels a model takes, as pi clamps to them.
	const levels = (m: any): string[] =>
		!m.reasoning
			? []
			: ["off", "minimal", "low", "medium", "high", "xhigh"].filter((l) => {
					const mapped = m.thinkingLevelMap?.[l];
					return mapped !== null && (l !== "xhigh" || mapped !== undefined);
				});
	const catalog = async (ctx: any) => {
		const models = await ctx.modelRegistry.getAvailable();
		report("Catalog", {
			models: models.map((m: any) => ({
				id: `${m.provider}/${m.id}`,
				name: m.name ?? m.id,
				description: m.provider,
				efforts: levels(m),
			})),
			commands: pi
				.getCommands()
				.filter((c: any) => !c.name.startsWith("sailboat-"))
				.map((c: any) => ({ name: c.name, description: c.description ?? "", source: c.sourceInfo?.scope === "project" ? "project" : "user" })),
		});
	};

	// How the app switches the model and thinking level of a running pi.
	pi.registerCommand("sailboat-model", {
		description: "Set by the Halyard app",
		handler: async (args: string, ctx: any) => {
			const id = args.trim();
			const slash = id.indexOf("/");
			const all = await ctx.modelRegistry.getAvailable();
			const model =
				(slash > 0 ? ctx.modelRegistry.find(id.slice(0, slash), id.slice(slash + 1)) : undefined) ??
				all.find((m: any) => m.id === id);
			if (!model || !(await pi.setModel(model))) ctx.ui.notify(`Cannot switch to ${id}`, "error");
		},
	});
	pi.registerCommand("sailboat-thinking", {
		description: "Set by the Halyard app",
		handler: async (args: string) => pi.setThinkingLevel(args.trim()),
	});

	pi.registerCommand("sailboat-rewind", {
		description: "Set by the Halyard app",
		handler: async (args: string, ctx: any) => {
			const id = args.trim();
			const result = await ctx.navigateTree(id, { summarize: false });
			if (result?.cancelled) return;
			// Moving in the tree writes nothing: without an entry here the
			// conversation would be back after a restart.
			pi.appendEntry("sailboat-rewind");
			// The app has the message to send again, not the terminal.
			ctx.ui.setEditorText("");
			report("Rewound", { message: id });
		},
	});

	pi.on("session_start", async (e: any, ctx: any) => {
		report("SessionStart", { ...about(ctx), source: e.reason });
		status(ctx);
		await catalog(ctx);
	});
	pi.on("model_select", (e: any, ctx: any) => {
		report("Model", { ...about(ctx), model: `${e.model.provider}/${e.model.id}`, source: e.source });
	});
	pi.on("thinking_level_select", (e: any, ctx: any) => {
		report("Model", { ...about(ctx), thinking_level: e.level });
	});
	pi.on("agent_start", (_e: any, ctx: any) => {
		report("UserPromptSubmit", about(ctx));
	});

	let streamedAt = 0;
	pi.on("message_update", (e: any) => {
		const text = textOf(e.message);
		if (!text || Date.now() - streamedAt < 300) return;
		streamedAt = Date.now();
		report("Stream", { message: text });
	});
	pi.on("message_end", (_e: any, ctx: any) => {
		// The session file is first written with the first reply.
		report("Saved", about(ctx));
	});

	pi.on("agent_end", (e: any, ctx: any) => {
		const last = [...e.messages].reverse().find((m: any) => m.role === "assistant");
		report("Stop", {
			...about(ctx),
			last_assistant_message: textOf(last),
			error: last?.stopReason === "error" ? (last.errorMessage ?? "error") : "",
			source: last?.stopReason ?? "",
		});
		status(ctx);
	});

	pi.on("tool_call", async (event: any, ctx: any) => {
		// Reading is not asked about, as pi itself would not.
		if (["read", "grep", "find", "ls"].includes(event.toolName)) return undefined;
		await queue;
		const out = await hook(
			"PermissionRequest",
			{ ...about(ctx), tool_name: event.toolName, tool_input: event.input, tool_use_id: event.toolCallId },
			ctx.signal,
		);
		let decision: any;
		try {
			decision = JSON.parse(out).hookSpecificOutput?.decision;
		} catch {
			decision = undefined;
		}
		if (decision?.behavior === "allow") return undefined;
		if (decision?.behavior === "deny") return { block: true, reason: decision.message ?? "Denied by the user" };
		// No answer (timed out, or sailboat is gone): ask here.
		if (ctx.signal?.aborted || !ctx.hasUI) return { block: true, reason: "Not approved" };
		const what = event.input?.command ?? event.input?.path ?? "";
		const choice = await ctx.ui.select(`Allow ${event.toolName}? ${what}`, ["Yes", "No"], { signal: ctx.signal });
		return choice === "Yes" ? undefined : { block: true, reason: "Denied by the user" };
	});
}
