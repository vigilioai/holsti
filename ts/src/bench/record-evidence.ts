// Records, on the test cluster with the novel fault injected, everything the
// GPU job for the reason path needs, so that job runs without a cluster:
//
//   brief    what the reflex agent hands to the reason agent, captured by
//            running the real reflex agent against a stand-in reason agent
//   tools    the read-only MCP tools as the reason agent sees them, with
//            their answers about this incident
//
// scripts/gpu/record-evidence.sh injects the fault, runs this and resets.
//   REASON_URL=http://127.0.0.1:17190 node record-evidence.mjs > out.json
import { randomUUID } from "node:crypto";
import type { AgentCard, Message } from "@a2a-js/sdk";
import {
  DefaultRequestHandler,
  InMemoryTaskStore,
  type AgentExecutor,
  type ExecutionEventBus,
  type RequestContext,
} from "@a2a-js/sdk/server";
import { A2AExpressApp } from "@a2a-js/sdk/server/express";
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import express from "express";
import { config } from "../config.js";
import { closeMcp, tool } from "../mcp/client.js";
import type { Recording } from "../mock/replay-mcp.js";
import { handleIncident, type Target } from "../reflex/agent.js";
import { VERSION } from "../version.js";

const WORKLOAD = process.env.WORKLOAD ?? "risk-engine";
const namespace = config.watchNamespace;

/** A reason agent that only keeps what it was sent. */
let brief = "";
class Capture implements AgentExecutor {
  async execute(
    ctx: RequestContext,
    bus: ExecutionEventBus,
  ): Promise<void> {
    brief = ctx.userMessage.parts
      .map((p) => (p.kind === "text" ? p.text : ""))
      .join("\n");
    const reply: Message = {
      kind: "message",
      messageId: randomUUID(),
      role: "agent",
      contextId: ctx.contextId,
      parts: [{ kind: "text", text: "recorded" }],
    };
    bus.publish(reply);
    bus.finished();
  }
  async cancelTask(): Promise<void> {}
}

function serveCapture(url: string) {
  const card: AgentCard = {
    name: "incident_reasoner",
    description: "Records the brief it is sent.",
    url,
    version: VERSION,
    protocolVersion: "0.3.0",
    capabilities: { streaming: false },
    defaultInputModes: ["text"],
    defaultOutputModes: ["text"],
    skills: [],
  };
  const app = express();
  new A2AExpressApp(
    new DefaultRequestHandler(card, new InMemoryTaskStore(), new Capture()),
  ).setupRoutes(app);
  return app.listen(Number(new URL(url).port), "127.0.0.1");
}

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

async function sick(): Promise<Target> {
  for (let i = 0; i < 90; i++) {
    const all = await tool<Target[]>("list_unhealthy", { namespace });
    const t = all.find((x) => x.workload === WORKLOAD);
    if (t) return t;
    await sleep(2000);
  }
  throw new Error(`${WORKLOAD} never became unhealthy`);
}

if (!config.reasonUrl) throw new Error("set REASON_URL for the stand-in");
const capture = serveCapture(config.reasonUrl);
const target = await sick();
const record = await handleIncident(target);
if (record.escalatedTo !== "reason")
  throw new Error(
    `expected a hand-over to the reason agent: ${record.why}`,
  );

// The tools as the reason agent sees them: a session without the write
// token is offered the read-only tools only.
const client = new Client({ name: "record-evidence", version: VERSION });
await client.connect(
  new StreamableHTTPClientTransport(new URL(config.mcpUrl)),
);
const { tools } = await client.listTools();
const call = async (name: string, args: Record<string, unknown>) => {
  const res = (await client.callTool({ name, arguments: args })) as {
    content?: { type: string; text?: string }[];
  };
  return res.content?.find((c) => c.type === "text")?.text ?? "null";
};
const pod = target.pod;
const deployment = WORKLOAD;
const answers: Record<string, string> = {
  list_unhealthy: await call("list_unhealthy", { namespace }),
  list_healthy: await call("list_healthy", { namespace }),
  describe_incident: await call("describe_incident", {
    namespace,
    pod,
    reason_hint: target.reason,
  }),
  pod_logs: await call("pod_logs", { namespace, pod, tail: 500 }),
  pod_logs_previous: await call("pod_logs", {
    namespace,
    pod,
    tail: 500,
    previous: true,
  }),
  rollout_history: await call("rollout_history", { namespace, deployment }),
  rollout_status: await call("rollout_status", { namespace, deployment }),
};
const previous = JSON.parse(answers.pod_logs_previous ?? "{}") as {
  log?: string;
};
const recording: Recording & Record<string, unknown> = {
  fault: "novel",
  namespace,
  workload: WORKLOAD,
  pod,
  recordedWith: VERSION,
  reflexRecord: {
    why: record.why,
    escalatedTo: record.escalatedTo,
    runbook: record.runbook,
    runbookProbability: record.runbookProbability,
  },
  brief,
  fatal: (previous.log ?? "").trim().split("\n").pop() ?? "",
  tools: tools.map((t) => ({
    name: t.name,
    description: t.description,
    inputSchema: t.inputSchema,
  })),
  answers,
};
console.log(JSON.stringify(recording, null, 1));
await client.close();
await closeMcp();
capture.close();
