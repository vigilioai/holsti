// An MCP server that answers from a recording. scripts/gpu/record-evidence.sh
// records, on the test cluster, the read-only tools exactly as the reason
// agent sees them: their names, descriptions and input schemas, and their
// answers about one incident. Served back here, the reason agent can be run
// against a real language model on a machine that has a GPU and no cluster.
//
// It knows one incident. Any pod or deployment it is asked about gets that
// incident's answer, which is enough for an agent that investigates the one
// incident it was given.
import { createServer } from "node:http";
import { Server } from "@modelcontextprotocol/sdk/server/index.js";
import { StreamableHTTPServerTransport } from "@modelcontextprotocol/sdk/server/streamableHttp.js";
import {
  CallToolRequestSchema,
  ListToolsRequestSchema,
} from "@modelcontextprotocol/sdk/types.js";
import { VERSION } from "../version.js";

export interface Recording {
  /** The tool list as the reason agent's MCP client received it. */
  tools: { name: string; description?: string; inputSchema: object }[];
  /** Text answers, by tool name; pod_logs also as pod_logs_previous. */
  answers: Record<string, string>;
}

/** The recorded answer for one call, a log cut to the requested tail. */
export function answer(
  rec: Recording,
  name: string,
  args: Record<string, unknown>,
): string | undefined {
  const key =
    name === "pod_logs" && args.previous === true
      ? "pod_logs_previous"
      : name;
  const text = rec.answers[key];
  if (text === undefined || name !== "pod_logs") return text;
  const tail = Number(args.tail ?? 0);
  if (!(tail > 0)) return text;
  const body = JSON.parse(text) as { log?: string };
  const lines = (body.log ?? "").trimEnd().split("\n");
  return JSON.stringify({ ...body, log: lines.slice(-tail).join("\n") });
}

function build(rec: Recording, calls: string[]): Server {
  const server = new Server(
    { name: "kube-ops-replay", version: VERSION },
    { capabilities: { tools: {} } },
  );
  server.setRequestHandler(ListToolsRequestSchema, async () => ({
    tools: rec.tools,
  }));
  server.setRequestHandler(CallToolRequestSchema, async (req) => {
    const args = (req.params.arguments ?? {}) as Record<string, unknown>;
    calls.push(
      req.params.name + (args.previous === true ? "(previous)" : ""),
    );
    const text = answer(rec, req.params.name, args);
    return text === undefined
      ? {
          isError: true,
          content: [
            { type: "text", text: `${req.params.name}: not recorded` },
          ],
        }
      : { content: [{ type: "text", text }] };
  });
  return server;
}

/** Serve the recording; `calls` collects the name of every tool called. */
export function serveReplayMcp(
  port: number,
  rec: Recording,
  calls: string[] = [],
): ReturnType<typeof createServer> {
  return createServer(async (req, res) => {
    if (req.method !== "POST") {
      res.writeHead(405).end();
      return;
    }
    const server = build(rec, calls);
    const transport = new StreamableHTTPServerTransport({
      sessionIdGenerator: undefined,
    });
    res.on("close", () => {
      void transport.close();
      void server.close();
    });
    await server.connect(transport);
    await transport.handleRequest(req, res);
  }).listen(port, "127.0.0.1");
}
