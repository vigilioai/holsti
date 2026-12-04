// Ask another agent over A2A and read its reply as JSON or text. Works
// against both servers in this project: the LangGraph retrieval agent,
// which answers with a Message, and the ADK reason agent, which answers
// with a Task.
import { randomUUID } from "node:crypto";
import type { Client } from "@a2a-js/sdk/client";
import { config } from "../config.js";
import { clientFactory } from "./auth.js";

const clients = new Map<string, Promise<Client>>();

/** Reject with a named error if `work` has not settled after `ms`. */
export function deadline<T>(
  work: Promise<T>,
  ms: number,
  what: string,
): Promise<T> {
  let timer: NodeJS.Timeout | undefined;
  const late = new Promise<never>((_, reject) => {
    timer = setTimeout(
      () => reject(new Error(`${what} gave no answer in ${ms} ms`)),
      ms,
    );
  });
  return Promise.race([work, late]).finally(() => clearTimeout(timer));
}

export async function a2aText(
  baseUrl: string,
  text: string,
  timeoutMs: number = config.agentTimeoutMs,
): Promise<string> {
  let client = clients.get(baseUrl);
  if (!client) {
    client = clientFactory().createFromUrl(baseUrl);
    // A failed first contact is not remembered, or one network blip at
    // start-up would make the agent unreachable for the life of the
    // process.
    client.catch(() => clients.delete(baseUrl));
    clients.set(baseUrl, client);
  }
  // One deadline covers both steps: reading the agent card on first
  // contact, and the message itself. A host that accepts the connection
  // and never answers must not hold an incident forever.
  const reply: any = await deadline(
    client.then((c) =>
      c.sendMessage({
        message: {
          kind: "message",
          messageId: randomUUID(),
          role: "user",
          parts: [{ kind: "text", text }],
        },
      }),
    ),
    timeoutMs,
    `A2A agent at ${baseUrl}`,
  );
  const parts: any[] =
    reply.kind === "message"
      ? reply.parts
      : [
          ...(reply.artifacts ?? []).flatMap((a: any) => a.parts ?? []),
          ...(reply.status?.message?.parts ?? []),
        ];
  return parts
    .filter((p) => p.kind === "text")
    .map((p) => p.text)
    .join("\n");
}

export async function a2aJson<T>(
  baseUrl: string,
  payload: unknown,
): Promise<T> {
  return JSON.parse(await a2aText(baseUrl, JSON.stringify(payload))) as T;
}
