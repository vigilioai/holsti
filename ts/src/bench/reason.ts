// The reason path on a real language model, without a cluster. The novel
// fault's evidence, recorded on the test cluster by
// scripts/gpu/record-evidence.sh, is served by the replay MCP server; the
// retrieval agent and the reason agent are the real ones, started here as
// child processes; every request the reason agent makes to the language
// model passes a recorder on its way to LLM_UPSTREAM, the gateway in front
// of vLLM. Prints one JSON document.
//
//   LLM_UPSTREAM=http://127.0.0.1:8080 SYSTEMONE_URL=http://von:8100 \
//     RUNS=3 node bench-reason.mjs fixtures/novel-evidence.json
import { spawn } from "node:child_process";
import { readFileSync } from "node:fs";
import { createServer } from "node:http";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { a2aText } from "../a2a/client.js";
import { serveReplayMcp, type Recording } from "../mock/replay-mcp.js";
import { message } from "../reflex/agent.js";

type Fixture = Recording & {
  brief: string;
  fatal: string;
  workload: string;
};
const fixture = JSON.parse(
  readFileSync(process.argv[2] ?? "fixtures/novel-evidence.json", "utf8"),
) as Fixture;
const upstream = (
  process.env.LLM_UPSTREAM ?? "http://127.0.0.1:8080"
).replace(/\/$/, "");
const model = process.env.LLM_MODEL ?? "Qwen/Qwen3.5-4B";
const runs = Number(process.env.RUNS ?? 3);
const PORT = { mcp: 7101, rag: 7102, reason: 7103, recorder: 7104 };

interface Turn {
  ms: number;
  promptTokens: number;
  completionTokens: number;
  toolCalls: string[];
  /** A tool call written into the text: the parser flags do not match. */
  callAsText: boolean;
}
let turns: Turn[] = [];
const mcpCalls: string[] = [];

// Between the reason agent and the model: forwards every request unchanged
// and keeps what the model answered.
const recorder = createServer((req, res) => {
  let raw = "";
  req.on("data", (c) => (raw += c));
  req.on("end", async () => {
    const t0 = performance.now();
    try {
      const r = await fetch(upstream + req.url, {
        method: req.method,
        headers: { "content-type": "application/json" },
        body: req.method === "POST" ? raw : undefined,
      });
      const text = await r.text();
      if (req.url?.endsWith("/chat/completions") && r.ok) {
        const body = JSON.parse(text);
        const msg = body.choices?.[0]?.message ?? {};
        turns.push({
          ms: Math.round(performance.now() - t0),
          promptTokens: body.usage?.prompt_tokens ?? 0,
          completionTokens: body.usage?.completion_tokens ?? 0,
          toolCalls: (msg.tool_calls ?? []).map(
            (c: { function?: { name?: string } }) => c.function?.name ?? "",
          ),
          callAsText: /<tool_call>|<function=/.test(
            String(msg.content ?? ""),
          ),
        });
      }
      res
        .writeHead(r.status, { "content-type": "application/json" })
        .end(text);
    } catch (err) {
      res.writeHead(502).end(message(err));
    }
  });
}).listen(PORT.recorder, "127.0.0.1");
const replay = serveReplayMcp(PORT.mcp, fixture, mcpCalls);

const here = dirname(fileURLToPath(import.meta.url));
const children = [
  spawn(process.execPath, [join(here, "rag-server.mjs")], {
    env: { ...process.env, PORT: String(PORT.rag) },
    stdio: ["ignore", "ignore", "inherit"],
  }),
  spawn(process.execPath, [join(here, "reason-server.mjs")], {
    env: {
      ...process.env,
      PORT: String(PORT.reason),
      LLM_BASE_URL: `http://127.0.0.1:${PORT.recorder}/v1`,
      LLM_MODEL: model,
      MCP_URL: `http://127.0.0.1:${PORT.mcp}/mcp`,
      RAG_URL: `http://127.0.0.1:${PORT.rag}`,
    },
    stdio: ["ignore", "ignore", "inherit"],
  }),
];
const stop = () => {
  for (const c of children) c.kill();
  recorder.close();
  replay.close();
};

async function ready(port: number): Promise<void> {
  for (let i = 0; i < 120; i++) {
    try {
      if ((await fetch(`http://127.0.0.1:${port}/healthz`)).ok) return;
    } catch {
      /* not yet */
    }
    await new Promise((r) => setTimeout(r, 1000));
  }
  throw new Error(`nothing answers on :${port}`);
}

try {
  await ready(PORT.rag);
  await ready(PORT.reason);
  const fatal = fixture.fatal.trim();
  const results = [];
  for (let i = 0; i < runs; i++) {
    turns = [];
    mcpCalls.length = 0;
    const t0 = performance.now();
    let answer: string;
    try {
      answer = await a2aText(
        `http://127.0.0.1:${PORT.reason}`,
        fixture.brief,
        300_000,
      );
    } catch (err) {
      answer = `reason agent failed: ${message(err)}`;
    }
    const toolCalls = turns.flatMap((t) => t.toolCalls);
    results.push({
      seconds: Number(((performance.now() - t0) / 1000).toFixed(1)),
      llmRequests: turns.length,
      promptTokens: turns.reduce((n, t) => n + t.promptTokens, 0),
      completionTokens: turns.reduce((n, t) => n + t.completionTokens, 0),
      slowestRequestMs: Math.max(0, ...turns.map((t) => t.ms)),
      toolCalls,
      mcpCalls: [...mcpCalls],
      checks: {
        callsAsStructuredToolCalls: !turns.some((t) => t.callAsText),
        loadedTheSkill: toolCalls.includes("load_skill"),
        readTheLogOfTheDeadContainer: mcpCalls.includes(
          "pod_logs(previous)",
        ),
        readTheRolloutHistory: mcpCalls.includes("rollout_history"),
        askedTheRetrievalAgent: toolCalls.includes("runbook_rag"),
        answerHasTheFourParts: [
          "DIAGNOSIS:",
          "EVIDENCE:",
          "RECOMMENDED ACTION:",
          "CONFIDENCE:",
        ].every((h) => answer.includes(h)),
        quotesTheFatalLineExactly: fatal !== "" && answer.includes(fatal),
      },
      answer,
    });
  }
  console.log(
    JSON.stringify(
      {
        model,
        upstream,
        workload: fixture.workload,
        fatal,
        briefChars: fixture.brief.length,
        runs: results,
      },
      null,
      1,
    ),
  );
} finally {
  stop();
}
