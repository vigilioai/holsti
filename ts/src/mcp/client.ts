// One MCP session shared by every agent in the process.
import { Client } from "@modelcontextprotocol/sdk/client/index.js";
import { StreamableHTTPClientTransport } from "@modelcontextprotocol/sdk/client/streamableHttp.js";
import { config } from "../config.js";
import { VERSION } from "../version.js";

let session: Promise<Client> | undefined;

function connect(): Promise<Client> {
  if (!session) {
    session = (async () => {
      const client = new Client({ name: "reflex-swarm", version: VERSION });
      const headers: Record<string, string> = {};
      if (config.mcpWriteToken)
        headers.authorization = `Bearer ${config.mcpWriteToken}`;
      await client.connect(
        new StreamableHTTPClientTransport(new URL(config.mcpUrl), {
          requestInit: { headers },
        }),
      );
      return client;
    })();
    // A failed first contact must not poison every later sweep.
    session.catch(() => {
      session = undefined;
    });
  }
  return session;
}

/**
 * Call a tool and parse its JSON text result. A tool error becomes an
 * exception.
 */
export async function tool<T = any>(
  name: string,
  args: Record<string, unknown>,
): Promise<T> {
  const client = await connect();
  const res = (await client.callTool({ name, arguments: args })) as {
    isError?: boolean;
    content?: { type: string; text?: string }[];
  };
  const body = res.content?.find((c) => c.type === "text")?.text ?? "null";
  if (res.isError) throw new Error(`${name}: ${body}`);
  return JSON.parse(body) as T;
}

export async function closeMcp(): Promise<void> {
  if (session) {
    const s = session;
    session = undefined;
    await (await s).close().catch(() => undefined);
  }
}
