// The project version, written into every bundle by esbuild.mjs from
// package.json, so the MCP servers and the A2A agent card report the
// release they belong to. Code compiled by tsc alone, such as the unit
// tests, reports "dev".
declare const __HOLSTI_VERSION__: string | undefined;

export const VERSION: string =
  typeof __HOLSTI_VERSION__ === "string" ? __HOLSTI_VERSION__ : "dev";
